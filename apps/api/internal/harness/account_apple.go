package harness

import (
	"context"
	"crypto"
	"crypto/rsa"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"math/big"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/gin-gonic/gin"
)

const (
	appleIssuer                   = "https://appleid.apple.com"
	appleAccountChallengeLifetime = 5 * time.Minute
)

type appleAccountVerifier struct {
	audience     string
	client       *http.Client
	mu           sync.Mutex
	keys         map[string]*rsa.PublicKey
	keysExpireAt time.Time
	nextFetchAt  time.Time
}

type appleAccountClaims struct {
	Issuer   string `json:"iss"`
	Audience string `json:"aud"`
	Subject  string `json:"sub"`
	Nonce    string `json:"nonce"`
	IssuedAt int64  `json:"iat"`
	Expires  int64  `json:"exp"`
}

func newAppleAccountVerifier(audience string) *appleAccountVerifier {
	if audience == "" {
		return nil
	}
	return &appleAccountVerifier{audience: audience, client: noRedirectClient(8 * time.Second)}
}

func (v *appleAccountVerifier) verify(ctx context.Context, token string, now time.Time) (appleAccountClaims, error) {
	var claims appleAccountClaims
	if v == nil || len(token) > 8192 {
		return claims, errAccountRejected
	}
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return claims, errAccountRejected
	}
	var header struct {
		ID        string   `json:"kid"`
		Algorithm string   `json:"alg"`
		Critical  []string `json:"crit"`
	}
	headerData, err := base64.RawURLEncoding.Strict().DecodeString(parts[0])
	if err != nil || json.Unmarshal(headerData, &header) != nil ||
		header.Algorithm != "RS256" || header.ID == "" || len(header.ID) > 128 || len(header.Critical) != 0 {
		return claims, errAccountRejected
	}
	payload, err := base64.RawURLEncoding.Strict().DecodeString(parts[1])
	if err != nil || json.Unmarshal(payload, &claims) != nil {
		return claims, errAccountRejected
	}
	if claims.Issuer != appleIssuer || claims.Audience != v.audience ||
		claims.Subject == "" || len(claims.Subject) > 255 || !validAccountSecret(claims.Nonce) ||
		claims.Expires <= now.Unix() || claims.IssuedAt < now.Add(-appleAccountChallengeLifetime).Unix() ||
		claims.IssuedAt > now.Add(time.Minute).Unix() || claims.Expires <= claims.IssuedAt {
		return claims, errAccountRejected
	}
	signature, err := base64.RawURLEncoding.Strict().DecodeString(parts[2])
	if err != nil {
		return claims, errAccountRejected
	}
	key, err := v.key(ctx, header.ID, now)
	if err != nil {
		return claims, err
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if rsa.VerifyPKCS1v15(key, crypto.SHA256, digest[:], signature) != nil {
		return claims, errAccountRejected
	}
	return claims, nil
}

func (v *appleAccountVerifier) key(ctx context.Context, id string, now time.Time) (*rsa.PublicKey, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if key := v.keys[id]; key != nil && now.Before(v.keysExpireAt) {
		return key, nil
	}
	if now.Before(v.nextFetchAt) {
		if now.Before(v.keysExpireAt) {
			return nil, errAccountRejected
		}
		return nil, ErrAuthUnavailable
	}
	// Unknown key IDs may trigger a fetch when Apple rotates keys, subject
	// to a process-wide cooldown so requests cannot amplify Apple traffic.
	v.nextFetchAt = now.Add(30 * time.Second)
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, appleIssuer+"/auth/keys", nil)
	if err != nil {
		return nil, ErrAuthUnavailable
	}
	response, err := v.client.Do(request)
	if err != nil {
		return nil, ErrAuthUnavailable
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, ErrAuthUnavailable
	}
	var jwks struct {
		Keys []struct {
			ID        string `json:"kid"`
			Use       string `json:"use"`
			Algorithm string `json:"alg"`
			Type      string `json:"kty"`
			Modulus   string `json:"n"`
			Exponent  string `json:"e"`
		} `json:"keys"`
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, 64<<10))
	if err != nil || json.Unmarshal(data, &jwks) != nil {
		return nil, ErrAuthUnavailable
	}
	keys := make(map[string]*rsa.PublicKey, len(jwks.Keys))
	for _, value := range jwks.Keys {
		if value.ID == "" || value.Type != "RSA" || value.Use != "sig" || value.Algorithm != "RS256" || value.Exponent != "AQAB" {
			continue
		}
		modulus, err := base64.RawURLEncoding.Strict().DecodeString(value.Modulus)
		if err != nil || len(modulus) < 256 || len(modulus) > 512 {
			continue
		}
		n := new(big.Int).SetBytes(modulus)
		if n.BitLen() < 2048 || n.Bit(0) == 0 {
			continue
		}
		keys[value.ID] = &rsa.PublicKey{N: n, E: 65537}
	}
	if len(keys) == 0 {
		return nil, ErrAuthUnavailable
	}
	v.keys, v.keysExpireAt = keys, now.Add(time.Hour)
	if key := keys[id]; key != nil {
		return key, nil
	}
	return nil, errAccountRejected
}

func (s *Server) issueAppleChallenge(c *gin.Context) {
	nonce := accountSecretString()
	now := s.now()
	_, err := s.accountAuth.db.ExecContext(c.Request.Context(), `WITH expired AS (
		DELETE FROM harness.account_apple_challenges WHERE digest IN
		(SELECT digest FROM harness.account_apple_challenges WHERE expires_at<=$2 LIMIT 128))
		INSERT INTO harness.account_apple_challenges (digest,expires_at) VALUES ($1,$3)`,
		accountDigest(nonce), now, now.Add(appleAccountChallengeLifetime))
	if err != nil {
		writeAccountError(c, err)
		return
	}
	c.JSON(http.StatusOK, gin.H{"nonce": nonce})
}

func (a *firstPartyAuth) signInWithApple(ctx context.Context, token string, now time.Time) (accountTokens, error) {
	claims, err := a.apple.verify(ctx, token, now)
	if err != nil {
		return accountTokens{}, err
	}
	tx, err := a.db.BeginTx(ctx, nil)
	if err != nil {
		return accountTokens{}, err
	}
	defer tx.Rollback()
	var consumed []byte
	err = tx.QueryRowContext(ctx, `DELETE FROM harness.account_apple_challenges
		WHERE digest=$1 AND expires_at>$2 RETURNING digest`, accountDigest(claims.Nonce), now).Scan(&consumed)
	if errors.Is(err, sql.ErrNoRows) {
		return accountTokens{}, errAccountRejected
	}
	if err != nil {
		return accountTokens{}, err
	}

	var user accountAuthUser
	err = tx.QueryRowContext(ctx, `SELECT id::text,email,email_verified_at FROM harness.accounts
		WHERE apple_subject=$1 AND disabled_at IS NULL FOR SHARE`, claims.Subject).
		Scan(&user.ID, &user.Email, &user.EmailVerifiedAt)
	if errors.Is(err, sql.ErrNoRows) {
		if err := tx.Commit(); err != nil {
			return accountTokens{}, err
		}
		return accountTokens{}, errAccountRejected
	}
	if err != nil {
		return accountTokens{}, err
	}
	return finishIdentitySession(ctx, tx, user, now)
}

func finishIdentitySession(ctx context.Context, tx *sql.Tx, user accountAuthUser, now time.Time) (accountTokens, error) {
	id := accountSecret()
	tokens := newAccountTokens(id, user)
	if _, err := tx.ExecContext(ctx, `INSERT INTO harness.account_sessions
		(id,account_id,access_digest,access_expires_at,refresh_digest,expires_at) VALUES ($1,$2,$3,$4,$5,$6)`,
		id, user.ID, accountDigest(tokens.Access), now.Add(accountAccessLifetime), accountDigest(tokens.Refresh),
		now.Add(accountSessionLifetime)); err != nil {
		return accountTokens{}, err
	}
	if err := tx.Commit(); err != nil {
		return accountTokens{}, err
	}
	return tokens, nil
}
