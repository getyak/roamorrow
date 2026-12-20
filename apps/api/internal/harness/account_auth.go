package harness

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"database/sql"
	"encoding/base64"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/mail"
	"net/netip"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
	"golang.org/x/crypto/bcrypt"
)

const (
	accountAccessLifetime  = 15 * time.Minute
	accountSessionLifetime = 30 * 24 * time.Hour
	accountAccessPrefix    = "rm_account_access_"
	accountRefreshPrefix   = "rm_account_refresh_"
)

var errAccountRejected = errors.New("account credentials rejected")

type firstPartyAuth struct {
	db        *sql.DB
	apple     *appleAccountVerifier
	dummyHash []byte
}

type accountAuthUser struct {
	ID              string    `json:"id"`
	Email           string    `json:"email"`
	EmailVerifiedAt time.Time `json:"email_confirmed_at"`
}

type accountTokens struct {
	Access    string          `json:"access_token"`
	Refresh   string          `json:"refresh_token"`
	ExpiresIn int             `json:"expires_in"`
	User      accountAuthUser `json:"user"`
}

func newFirstPartyAuth(db *sql.DB, appleClientID string) *firstPartyAuth {
	// Unknown accounts take the same password verification path as accounts
	// with a standard cost bcrypt hash.
	dummyHash, _ := bcrypt.GenerateFromPassword([]byte("unused-account-verification"), bcrypt.DefaultCost)
	return &firstPartyAuth{db: db, apple: newAppleAccountVerifier(appleClientID), dummyHash: dummyHash}
}

func accountSecret() []byte {
	secret := make([]byte, 32)
	_, _ = rand.Read(secret)
	return secret
}

func accountSecretString() string {
	return base64.RawURLEncoding.EncodeToString(accountSecret())
}

func accountDigest(token string) []byte {
	digest := sha256.Sum256([]byte(token))
	return digest[:]
}

func validAccountSecret(value string) bool {
	if len(value) != 43 {
		return false
	}
	_, err := base64.RawURLEncoding.Strict().DecodeString(value)
	return err == nil
}

func accountTokenID(token, prefix string) ([]byte, bool) {
	body, ok := strings.CutPrefix(token, prefix)
	if !ok {
		return nil, false
	}
	id, secret, ok := strings.Cut(body, ".")
	if !ok || !validAccountSecret(id) || !validAccountSecret(secret) {
		return nil, false
	}
	decoded, err := base64.RawURLEncoding.Strict().DecodeString(id)
	return decoded, err == nil
}

func newAccountTokens(id []byte, user accountAuthUser) accountTokens {
	prefix := base64.RawURLEncoding.EncodeToString(id) + "."
	return accountTokens{
		Access:    accountAccessPrefix + prefix + accountSecretString(),
		Refresh:   accountRefreshPrefix + prefix + accountSecretString(),
		ExpiresIn: int(accountAccessLifetime / time.Second),
		User:      user,
	}
}

func (a *firstPartyAuth) Verify(ctx context.Context, token string) (Identity, error) {
	user, err := a.user(ctx, token, time.Now())
	return Identity{ID: user.ID, Email: user.Email}, err
}

func (a *firstPartyAuth) user(ctx context.Context, token string, now time.Time) (accountAuthUser, error) {
	var user accountAuthUser
	if _, ok := accountTokenID(token, accountAccessPrefix); !ok {
		return user, errAccountRejected
	}
	err := a.db.QueryRowContext(ctx, `SELECT a.id::text,a.email,a.email_verified_at
		FROM harness.account_sessions s JOIN harness.accounts a ON a.id=s.account_id
		WHERE s.access_digest=$1 AND s.revoked_at IS NULL AND a.disabled_at IS NULL
		  AND s.access_expires_at>$2 AND s.expires_at>$2`, accountDigest(token), now).
		Scan(&user.ID, &user.Email, &user.EmailVerifiedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return user, errAccountRejected
	}
	return user, err
}

func firstPartyEmail(raw string) (string, bool) {
	normalized := strings.ToLower(strings.TrimSpace(raw))
	if len(normalized) > 254 {
		return "", false
	}
	address, err := mail.ParseAddress(normalized)
	return normalized, err == nil && address.Address == normalized
}

func (a *firstPartyAuth) verifyPassword(ctx context.Context, email, password string) (accountAuthUser, string, error) {
	email, valid := firstPartyEmail(email)
	if !valid || len(password) == 0 || len(password) > 72 {
		return accountAuthUser{}, "", errAccountRejected
	}
	var user accountAuthUser
	var passwordHash string
	err := a.db.QueryRowContext(ctx, `SELECT id::text,email,email_verified_at,password_hash
		FROM harness.accounts WHERE email=$1 AND disabled_at IS NULL AND password_hash IS NOT NULL`, email).
		Scan(&user.ID, &user.Email, &user.EmailVerifiedAt, &passwordHash)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return accountAuthUser{}, "", err
	}
	cost, costErr := bcrypt.Cost([]byte(passwordHash))
	usable := err == nil && costErr == nil && cost >= 8 && cost <= 14
	checkHash := a.dummyHash
	if usable {
		checkHash = []byte(passwordHash)
	}
	if bcrypt.CompareHashAndPassword(checkHash, []byte(password)) != nil || !usable {
		return accountAuthUser{}, "", errAccountRejected
	}

	return user, passwordHash, nil
}

func (a *firstPartyAuth) password(ctx context.Context, email, password string, now time.Time) (accountTokens, error) {
	user, passwordHash, err := a.verifyPassword(ctx, email, password)
	if err != nil {
		return accountTokens{}, err
	}

	id := accountSecret()
	tokens := newAccountTokens(id, user)
	result, err := a.db.ExecContext(ctx, `INSERT INTO harness.account_sessions
		(id,account_id,access_digest,access_expires_at,refresh_digest,expires_at)
		SELECT $1,id,$2,$3,$4,$5 FROM harness.accounts
		WHERE id=$6 AND disabled_at IS NULL AND password_hash=$7 AND email=$8`,
		id, accountDigest(tokens.Access), now.Add(accountAccessLifetime), accountDigest(tokens.Refresh),
		now.Add(accountSessionLifetime), user.ID, passwordHash, user.Email)
	if err != nil {
		return accountTokens{}, err
	}
	if rows, err := result.RowsAffected(); err != nil || rows != 1 {
		return accountTokens{}, errAccountRejected
	}
	return tokens, nil
}

func (a *firstPartyAuth) refresh(ctx context.Context, token string, now time.Time) (accountTokens, error) {
	id, ok := accountTokenID(token, accountRefreshPrefix)
	if !ok {
		return accountTokens{}, errAccountRejected
	}
	tx, err := a.db.BeginTx(ctx, nil)
	if err != nil {
		return accountTokens{}, err
	}
	defer tx.Rollback()

	var user accountAuthUser
	var previousAccess, previousRefresh []byte
	var expires time.Time
	err = tx.QueryRowContext(ctx, `SELECT a.id::text,a.email,a.email_verified_at,s.access_digest,s.refresh_digest,s.expires_at
		FROM harness.account_sessions s JOIN harness.accounts a ON a.id=s.account_id
		WHERE s.id=$1 AND s.expires_at>$2 AND s.revoked_at IS NULL AND a.disabled_at IS NULL FOR UPDATE OF s`, id, now).
		Scan(&user.ID, &user.Email, &user.EmailVerifiedAt, &previousAccess, &previousRefresh, &expires)
	if errors.Is(err, sql.ErrNoRows) {
		return accountTokens{}, errAccountRejected
	}
	if err != nil {
		return accountTokens{}, err
	}

	presented := accountDigest(token)
	if subtle.ConstantTimeCompare(presented, previousRefresh) != 1 {
		var replayed bool
		if err := tx.QueryRowContext(ctx, `SELECT EXISTS (SELECT 1 FROM harness.account_rotated_tokens
			WHERE refresh_digest=$1 AND session_id=$2)`, presented, id).Scan(&replayed); err != nil {
			return accountTokens{}, err
		}
		if replayed {
			if _, err := tx.ExecContext(ctx, `UPDATE harness.account_sessions SET revoked_at=$2 WHERE id=$1`, id, now); err != nil {
				return accountTokens{}, err
			}
			if err := tx.Commit(); err != nil {
				return accountTokens{}, err
			}
		}
		return accountTokens{}, errAccountRejected
	}

	tokens := newAccountTokens(id, user)
	accessExpiry := now.Add(accountAccessLifetime)
	if expires.Before(accessExpiry) {
		accessExpiry = expires
	}
	tokens.ExpiresIn = int(accessExpiry.Sub(now) / time.Second)
	if tokens.ExpiresIn < 1 {
		return accountTokens{}, errAccountRejected
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO harness.account_rotated_tokens (refresh_digest,access_digest,session_id) VALUES ($1,$2,$3)`, previousRefresh, previousAccess, id); err != nil {
		return accountTokens{}, err
	}
	if _, err := tx.ExecContext(ctx, `UPDATE harness.account_sessions SET access_digest=$2,refresh_digest=$3,access_expires_at=$4 WHERE id=$1`,
		id, accountDigest(tokens.Access), accountDigest(tokens.Refresh), accessExpiry); err != nil {
		return accountTokens{}, err
	}
	if err := tx.Commit(); err != nil {
		return accountTokens{}, err
	}
	return tokens, nil
}

func (a *firstPartyAuth) logout(ctx context.Context, token string, now time.Time) error {
	id, ok := accountTokenID(token, accountAccessPrefix)
	if !ok {
		return nil
	}
	tx, err := a.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var current []byte
	err = tx.QueryRowContext(ctx, `SELECT access_digest FROM harness.account_sessions WHERE id=$1 AND revoked_at IS NULL FOR UPDATE`, id).Scan(&current)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	provided := accountDigest(token)
	if subtle.ConstantTimeCompare(provided, current) != 1 {
		var rotated bool
		if err := tx.QueryRowContext(ctx, `SELECT EXISTS (SELECT 1 FROM harness.account_rotated_tokens
			WHERE access_digest=$1 AND session_id=$2)`, provided, id).Scan(&rotated); err != nil || !rotated {
			return err
		}
	}
	if _, err := tx.ExecContext(ctx, `UPDATE harness.account_sessions SET revoked_at=$2 WHERE id=$1`, id, now); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Server) registerAccountAuth(r *gin.Engine) {
	auth := r.Group("/auth/v1", s.limitAccountAuth)
	auth.GET("/settings", func(c *gin.Context) {
		c.JSON(http.StatusOK, gin.H{"account_provider": "roamorrow", "external": gin.H{"apple": s.accountAuth.apple != nil, "google": s.cfg.googleLoginEnabled()}, "private_server": s.cfg.PrivateServer, "protocol": 1, "pairing": gin.H{"enabled": s.cfg.PrivateServer}})
	})
	if s.cfg.googleLoginEnabled() {
		auth.GET("/authorize", s.startGoogleLogin)
		auth.GET("/google/callback", s.returnGoogleLogin)
	}
	auth.POST("/token", s.issueAccountToken)
	auth.GET("/user", func(c *gin.Context) {
		token := accountBearer(c)
		user, err := s.accountAuth.user(c.Request.Context(), token, s.now())
		if err != nil {
			writeAccountError(c, err)
			return
		}
		c.JSON(http.StatusOK, user)
	})
	auth.POST("/logout", func(c *gin.Context) {
		token := accountBearer(c)
		if err := s.accountAuth.logout(c.Request.Context(), token, s.now()); err != nil {
			writeAccountError(c, err)
			return
		}
		c.Status(http.StatusNoContent)
	})
	if s.accountAuth.apple != nil {
		auth.POST("/apple/challenge", s.issueAppleChallenge)
	}
}

func accountBearer(c *gin.Context) string {
	token, ok := strings.CutPrefix(c.GetHeader("Authorization"), "Bearer ")
	if !ok {
		return ""
	}
	return token
}

func (s *Server) accountAuthClient(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	peer, err := netip.ParseAddr(host)
	if err != nil {
		return host
	}
	peer = peer.Unmap()
	// The configured ingress replaces X-Forwarded-For with the verified client
	// address. Direct peers and ambiguous headers use the transport peer.
	if peer == s.cfg.AuthProxyIP {
		forwarded := r.Header.Values("X-Forwarded-For")
		if len(forwarded) == 1 {
			if client, err := netip.ParseAddr(strings.TrimSpace(forwarded[0])); err == nil && client.Zone() == "" {
				return client.Unmap().String()
			}
		}
	}
	return peer.String()
}

func (s *Server) acquireAccountAuth(c *gin.Context) (func(), error) {
	return s.footprintLoginLimiter.Acquire(accountAuthBucket(s.accountAuthClient(c.Request), "first-party"))
}

func accountAuthBucket(host, category string) string {
	group := sha256.Sum256([]byte(host))
	return fmt.Sprintf("%s:%02x", category, group[0])
}

func (s *Server) limitAccountAuth(c *gin.Context) {
	c.Header("Cache-Control", "no-store")
	var release func()
	var err error
	if c.FullPath() == "/auth/v1/apple/challenge" || c.FullPath() == "/auth/v1/token" && c.Query("grant_type") != "refresh_token" {
		release, err = s.acquireAccountAuth(c)
	} else {
		release, err = s.authLimiter.Acquire(accountAuthBucket(s.accountAuthClient(c.Request), "account-session"))
	}
	if err != nil {
		c.AbortWithStatusJSON(http.StatusTooManyRequests, gin.H{"error": "authentication temporarily limited"})
		return
	}
	defer release()
	c.Next()
}

func writeAccountError(c *gin.Context, err error) {
	if errors.Is(err, errAccountRejected) {
		failJSON(c, http.StatusUnauthorized, "credentials rejected")
		return
	}
	failJSON(c, http.StatusServiceUnavailable, "account sign-in unavailable")
}

func (s *Server) issueAccountToken(c *gin.Context) {
	var input struct {
		Email      string `json:"email"`
		Password   string `json:"password"`
		Refresh    string `json:"refresh_token"`
		Ticket     string `json:"ticket"`
		AuthCode   string `json:"auth_code"`
		Verifier   string `json:"code_verifier"`
		AppleToken string `json:"id_token"`
	}
	if decodeStrict(c, &input, 16<<10) != nil {
		failJSON(c, http.StatusBadRequest, "invalid sign-in request")
		return
	}
	var tokens accountTokens
	var err error
	now := s.now()
	switch c.Query("grant_type") {
	case "pkce":
		tokens, err = s.googleLogin(c.Request.Context(), input.AuthCode, input.Verifier, now)
	case "private_pair":
		if !s.cfg.PrivateServer {
			writeAccountError(c, errAccountRejected)
			return
		}
		tokens, err = s.accountAuth.redeem(c.Request.Context(), input.Ticket, now)
	case "password":
		tokens, err = s.accountAuth.password(c.Request.Context(), input.Email, input.Password, now)
	case "refresh_token":
		tokens, err = s.accountAuth.refresh(c.Request.Context(), input.Refresh, now)
	case "id_token":
		tokens, err = s.accountAuth.signInWithApple(c.Request.Context(), input.AppleToken, now)
	default:
		failJSON(c, http.StatusBadRequest, "unsupported sign-in method")
		return
	}
	if err != nil {
		writeAccountError(c, err)
		return
	}
	c.JSON(http.StatusOK, tokens)
}
