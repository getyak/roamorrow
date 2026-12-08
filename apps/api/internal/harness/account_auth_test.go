package harness

import (
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
	"golang.org/x/crypto/bcrypt"
)

func testAccountUUID() string {
	id := hex.EncodeToString(accountSecret()[:16])
	return id[:8] + "-" + id[8:12] + "-" + id[12:16] + "-" + id[16:20] + "-" + id[20:]
}

func TestFirstPartyAuthDoesNotFallBack(t *testing.T) {
	server := NewServer(Config{FirstPartyAuth: true, SupabaseURL: "https://example.test", SupabaseAnonKey: "example"}, nil, nil)
	if server.verifier != nil || server.cfg.Capabilities(false).EmailAuth {
		t.Fatal("missing first-party database exposed a hosted account fallback")
	}
}

func TestAuthProxyConfigRejectsAddressRanges(t *testing.T) {
	t.Setenv("HARNESS_AUTH_PROXY_IP", "127.0.0.0/8")
	if _, err := LoadConfig(); err == nil || !strings.Contains(err.Error(), "HARNESS_AUTH_PROXY_IP") {
		t.Fatalf("expected an exact proxy address validation error, got %v", err)
	}
}

func TestFirstPartyAuthProxyAdmission(t *testing.T) {
	t.Setenv("HARNESS_AUTH_PROXY_IP", "127.0.0.1")
	cfg, err := LoadConfig()
	if err != nil {
		t.Fatal(err)
	}
	const tokenPath = "/auth/v1/token?grant_type=password"
	for _, tc := range []struct {
		name      string
		peer      string
		forwarded [2][]string
		want      int
	}{
		{"distinct clients through trusted proxy", "127.0.0.1:4437", [2][]string{{"192.0.2.11"}, {"198.51.100.15"}}, http.StatusNoContent},
		{"same client through trusted proxy", "127.0.0.1:4437", [2][]string{{"192.0.2.11"}, {"192.0.2.11"}}, http.StatusTooManyRequests},
		{"direct client cannot change its bucket", "203.0.113.2:4437", [2][]string{{"192.0.2.11"}, {"198.51.100.15"}}, http.StatusTooManyRequests},
		{"ambiguous headers fall back to the peer", "127.0.0.1:4437", [2][]string{{"192.0.2.11, 198.51.100.15"}, {"192.0.2.12", "198.51.100.16"}}, http.StatusTooManyRequests},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := NewServer(cfg, nil, nil)
			server.footprintLoginLimiter = NewLimiter(1, 2, 8)
			router := gin.New()
			router.POST("/auth/v1/token", server.limitAccountAuth, func(c *gin.Context) {
				c.Status(http.StatusNoContent)
			})
			for i, forwarded := range tc.forwarded {
				req := httptest.NewRequest(http.MethodPost, tokenPath, nil)
				req.RemoteAddr = tc.peer
				for _, value := range forwarded {
					req.Header.Add("X-Forwarded-For", value)
				}
				out := httptest.NewRecorder()
				router.ServeHTTP(out, req)
				want := http.StatusNoContent
				if i == 1 {
					want = tc.want
				}
				if out.Code != want {
					t.Fatalf("request %d: got status %d, want %d", i+1, out.Code, want)
				}
			}
		})
	}
}

func TestFirstPartyAuthLive(t *testing.T) {
	dsn := os.Getenv("FOOTPRINTS_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("disposable Harness PostgreSQL required")
	}
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	accountID := testAccountUUID()
	email := accountID + "@example.test"
	subject := "apple-" + accountID
	password := "synthetic test password"
	hash, err := bcrypt.GenerateFromPassword([]byte(password), bcrypt.DefaultCost)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`INSERT INTO harness.accounts (id,email,email_verified_at,password_hash,apple_subject)
		VALUES ($1,$2,NOW(),$3,$4)`, accountID, email, string(hash), subject); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_, _ = db.Exec(`DELETE FROM harness.footprint_grants WHERE user_id=$1`, accountID)
		_, _ = db.Exec(`DELETE FROM harness.accounts WHERE id=$1`, accountID)
	})

	server := NewServer(Config{FirstPartyAuth: true, AppleClientID: "com.example.app", FootprintOAuthOrigin: "https://accounts.example.test"}, NewPostgresStore(db), db)
	now := time.Now()
	server.now = func() time.Time { return now }
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	server.accountAuth.apple.keys = map[string]*rsa.PublicKey{"fixture": &key.PublicKey}
	server.accountAuth.apple.keysExpireAt = now.Add(time.Hour)
	router := gin.New()
	server.Register(router)

	request := func(method, path, body, bearer string) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		if bearer != "" {
			req.Header.Set("Authorization", "Bearer "+bearer)
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "application/json")
		out := httptest.NewRecorder()
		router.ServeHTTP(out, req)
		return out
	}
	post := func(grant string, payload map[string]string, expected int) accountTokens {
		t.Helper()
		body, _ := json.Marshal(payload)
		result := request(http.MethodPost, "/auth/v1/token?grant_type="+grant, string(body), "")
		if result.Code != expected {
			t.Fatalf("%s status = %d; want %d", grant, result.Code, expected)
		}
		var tokens accountTokens
		if expected == http.StatusOK {
			if err := json.Unmarshal(result.Body.Bytes(), &tokens); err != nil {
				t.Fatal(err)
			}
			if tokens.User.ID != accountID || tokens.User.Email != email {
				t.Fatal("original identity changed")
			}
		}
		return tokens
	}
	post("password", map[string]string{"email": email, "password": "wrong"}, 401)
	first := post("password", map[string]string{"email": strings.ToUpper(email), "password": password}, 200)
	if got := request(http.MethodGet, "/v1/harness/profile", "", first.Access); got.Code != 200 {
		t.Fatalf("profile = %d", got.Code)
	}
	second := post("refresh_token", map[string]string{"refresh_token": first.Refresh}, 200)
	post("refresh_token", map[string]string{"refresh_token": first.Refresh}, 401)
	if got := request(http.MethodGet, "/v1/harness/profile", "", second.Access); got.Code != 401 {
		t.Fatalf("replayed session read profile: %d", got.Code)
	}

	challenge := request(http.MethodPost, "/auth/v1/apple/challenge", `{}`, "")
	var nonce map[string]string
	if challenge.Code != 200 || json.Unmarshal(challenge.Body.Bytes(), &nonce) != nil || nonce["nonce"] == "" {
		t.Fatal("could not obtain Apple nonce")
	}
	claims := appleAccountClaims{Issuer: appleIssuer, Audience: "com.example.app", Subject: subject,
		Nonce: nonce["nonce"], IssuedAt: now.Unix(), Expires: now.Add(time.Hour).Unix()}
	wrongAudience := claims
	wrongAudience.Audience = "com.example.other"
	post("id_token", map[string]string{"id_token": signAccountAppleFixture(t, key, wrongAudience)}, 401)
	proof := signAccountAppleFixture(t, key, claims)
	appleTokens := post("id_token", map[string]string{"id_token": proof}, 200)
	post("id_token", map[string]string{"id_token": proof}, 401)

	legacyGrant := accountSecretString()
	if _, err := db.Exec(`INSERT INTO harness.footprint_grants (user_id,digest,raw_tracks,photo_previews)
		VALUES ($1,$2,false,false)`, accountID, accountDigest(legacyGrant)); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`UPDATE harness.accounts SET disabled_at=NOW() WHERE id=$1`, accountID); err != nil {
		t.Fatal(err)
	}
	if got := request(http.MethodGet, "/auth/v1/user", "", appleTokens.Access); got.Code != 401 {
		t.Fatalf("disabled native identity accepted: %d", got.Code)
	}
	if got := request(http.MethodPost, "/mcp/footprints", `{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}`, legacyGrant); got.Code != 401 {
		t.Fatalf("disabled MCP owner accepted: %d", got.Code)
	}
}

func signAccountAppleFixture(t *testing.T, key *rsa.PrivateKey, claims appleAccountClaims) string {
	t.Helper()
	payload, err := json.Marshal(claims)
	if err != nil {
		t.Fatal(err)
	}
	unsigned := base64.RawURLEncoding.EncodeToString([]byte(`{"kid":"fixture","alg":"RS256"}`)) + "." + base64.RawURLEncoding.EncodeToString(payload)
	digest := sha256.Sum256([]byte(unsigned))
	signature, err := rsa.SignPKCS1v15(rand.Reader, key, crypto.SHA256, digest[:])
	if err != nil {
		t.Fatal(err)
	}
	return unsigned + "." + base64.RawURLEncoding.EncodeToString(signature)
}

func TestFirstPartyRejectsAppleTokenWithoutAnAudience(t *testing.T) {
	auth := newFirstPartyAuth(nil, "")
	_, err := auth.signInWithApple(context.Background(), "", time.Now())
	if !errors.Is(err, errAccountRejected) {
		t.Fatalf("error = %v", err)
	}
}
