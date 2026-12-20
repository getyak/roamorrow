package harness

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
)

func TestManagedLoginConfiguration(t *testing.T) {
	cfg := Config{GoogleClientID: "client", GoogleClientSecret: "secret", TokenKey: make([]byte, 32), GoogleLoginRedirect: "https://example.test" + googleLoginCallback}
	if !cfg.googleLoginEnabled() {
		t.Fatal("missing configured provider")
	}
	cfg.PrivateServer = true
	if cfg.googleLoginEnabled() {
		t.Fatal("managed Google login on a private deployment")
	}
	cfg.PrivateServer = false
	for _, origin := range []string{"http://example.test", "https://user@example.test", "https://example.test/extra"} {
		cfg.GoogleLoginRedirect = origin + googleLoginCallback
		if cfg.googleLoginEnabled() {
			t.Fatal("accepted wrong redirect")
		}
	}
}

func TestGoogleLoginPostgres(t *testing.T) {
	dsn := os.Getenv("FOOTPRINTS_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("disposable Harness PostgreSQL required")
	}
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	id := testAccountUUID()
	verifier := accountSecretString()
	challenge := sha256.Sum256([]byte(verifier))
	callback := "https://example.test" + googleLoginCallback
	fixture := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.URL.Path == "/token" && r.FormValue("code") == "fixture" && r.FormValue("code_verifier") == verifier && r.FormValue("redirect_uri") == callback:
			fmt.Fprint(w, `{"access_token":"fixture-access","expires_in":3600,"token_type":"Bearer"}`)
		case r.URL.Path == "/userinfo" && r.Header.Get("Authorization") == "Bearer fixture-access":
			fmt.Fprintf(w, `{"sub":%q,"email":"different@example.test"}`, id)
		default:
			w.WriteHeader(http.StatusBadRequest)
		}
	}))
	defer fixture.Close()
	cfg := Config{FirstPartyAuth: true, GoogleClientID: "client", GoogleClientSecret: "fixture", TokenKey: make([]byte, 32), GoogleLoginRedirect: callback, GoogleAuthURL: fixture.URL + "/authorize", GoogleTokenURL: fixture.URL + "/token", GoogleUserInfoURL: fixture.URL + "/userinfo"}
	s := NewServer(cfg, NewPostgresStore(db), db)
	router := gin.New()
	s.Register(router)
	get := func(path string) *httptest.ResponseRecorder {
		out := httptest.NewRecorder()
		router.ServeHTTP(out, httptest.NewRequest(http.MethodGet, path, nil))
		return out
	}
	q := url.Values{"provider": {"google"}, "redirect_to": {nativeLoginCallback}, "code_challenge_method": {"s256"}, "code_challenge": {base64.RawURLEncoding.EncodeToString(challenge[:])}}
	out := get("/auth/v1/authorize?" + q.Encode())
	target, err := url.Parse(out.Header().Get("Location"))
	if err != nil || out.Code != 302 || target.Query().Get("code_challenge") != q.Get("code_challenge") {
		t.Fatalf("authorize: %d", out.Code)
	}
	path := googleLoginCallback + "?code=fixture&state=" + target.Query().Get("state")
	if r := get(path); r.Code != 302 || !strings.HasPrefix(r.Header().Get("Location"), nativeLoginCallback+"?code=") {
		t.Fatalf("callback: %d", r.Code)
	}
	if get(path).Code == 302 {
		t.Fatal("state replay accepted")
	}
	ctx := context.Background()
	if _, err = s.googleLogin(ctx, "fixture", verifier, time.Now()); err == nil {
		t.Fatal("unbound subject authenticated")
	}
	_, err = db.Exec("INSERT INTO harness.accounts(id,email,email_verified_at,password_hash,google_subject) VALUES ($1,$2,now(),$3,$4)", id, id+"@example.test", string(s.accountAuth.dummyHash), id)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Exec("DELETE FROM harness.accounts WHERE id=$1", id)
	if _, err = s.googleLogin(ctx, "fixture", accountSecretString(), time.Now()); err == nil {
		t.Fatal("incorrect proof accepted")
	}
	tokens, err := s.googleLogin(ctx, "fixture", verifier, time.Now())
	if err != nil || tokens.User.ID != id {
		t.Fatalf("bound identity failed: %v", err)
	}
}
