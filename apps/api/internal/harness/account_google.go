package harness

import (
	"context"
	"database/sql"
	"errors"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
)

const googleLoginCallback = "/auth/v1/google/callback"
const nativeLoginCallback = "solocompass://account-sign-in"

func (cfg Config) googleLoginEnabled() bool {
	u, err := url.Parse(cfg.GoogleLoginRedirect)
	return !cfg.PrivateServer && cfg.GoogleClientID != "" && cfg.GoogleClientSecret != "" && len(cfg.TokenKey) == 32 && err == nil && u.Scheme == "https" && u.Hostname() != "" && u.User == nil && u.Path == googleLoginCallback && u.RawQuery == "" && u.Fragment == ""
}

// The browser only carries a single-use authorization code. The app holds the
// verifier and Google checks it at exchange, even if another app opens the URL.
func (s *Server) startGoogleLogin(c *gin.Context) {
	challenge := c.Query("code_challenge")
	if c.Query("provider") != "google" || c.Query("redirect_to") != nativeLoginCallback || !strings.EqualFold(c.Query("code_challenge_method"), "S256") || !validAccountSecret(challenge) {
		writeAccountError(c, errAccountRejected)
		return
	}
	state := accountSecretString()
	_, err := s.accountAuth.db.ExecContext(c.Request.Context(), `WITH deleted AS (DELETE FROM harness.login_states WHERE expires_at<now())
 INSERT INTO harness.login_states VALUES ($1,now()+interval '5 minutes')`, accountDigest(state))
	if err != nil {
		writeAccountError(c, err)
		return
	}
	q := url.Values{"client_id": {s.cfg.GoogleClientID}, "redirect_uri": {s.cfg.GoogleLoginRedirect}, "response_type": {"code"}, "scope": {"openid email"}, "state": {state}, "code_challenge": {challenge}, "code_challenge_method": {"S256"}}
	c.Redirect(http.StatusFound, s.cfg.GoogleAuthURL+"?"+q.Encode())
}
func (s *Server) returnGoogleLogin(c *gin.Context) {
	code, state := c.Query("code"), c.Query("state")
	if !validAccountSecret(state) || code == "" || len(code) > 1024 {
		writeAccountError(c, errAccountRejected)
		return
	}
	res, err := s.accountAuth.db.ExecContext(c.Request.Context(), "DELETE FROM harness.login_states WHERE digest=$1 AND expires_at>now()", accountDigest(state))
	if err != nil {
		writeAccountError(c, err)
		return
	}
	if n, _ := res.RowsAffected(); n != 1 {
		writeAccountError(c, errAccountRejected)
		return
	}
	c.Header("Referrer-Policy", "no-referrer")
	c.Redirect(http.StatusFound, nativeLoginCallback+"?code="+url.QueryEscape(code))
}
func (s *Server) googleLogin(ctx context.Context, code, verifier string, now time.Time) (accountTokens, error) {
	cfg := s.cfg
	if !cfg.googleLoginEnabled() || !validAccountSecret(verifier) || code == "" || len(code) > 1024 {
		return accountTokens{}, errAccountRejected
	}
	cfg.GoogleRedirectURI = cfg.GoogleLoginRedirect
	g := newGoogleAPI(cfg)
	tok, err := g.ExchangeCode(ctx, code, verifier)
	if err != nil {
		return accountTokens{}, errAccountRejected
	}
	ident := g.FetchGoogleIdentity(ctx, tok)
	if ident.Subject == "" {
		return accountTokens{}, errAccountRejected
	}
	tx, err := s.accountAuth.db.BeginTx(ctx, nil)
	if err != nil {
		return accountTokens{}, err
	}
	defer tx.Rollback()
	var u accountAuthUser
	err = tx.QueryRowContext(ctx, "SELECT id::text,email,email_verified_at FROM harness.accounts WHERE google_subject=$1 AND disabled_at IS NULL FOR SHARE", ident.Subject).Scan(&u.ID, &u.Email, &u.EmailVerifiedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return accountTokens{}, errAccountRejected
	}
	if err != nil {
		return accountTokens{}, err
	}
	return finishIdentitySession(ctx, tx, u, now)
}
