package harness

import (
	"encoding/base64"
	"errors"
	"net/http"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/travel"
	"github.com/getyak/solo-compass/api/migrate"
)

func TestCalendarAddressBelongsToVerifiedAccountAndExpires(t *testing.T) {
	h := newTestHarness(t)
	now := time.Date(2026, 12, 3, 12, 0, 0, 0, time.UTC)
	h.srv.now = func() time.Time { return now }
	h.auth("caller-a", "alice", "alice@example.test")
	h.auth("caller-b", "bob", "bob@example.test")
	const path = "/v1/travel/calendar/coordination-address"
	if w := doJSON(t, h, "GET", path, "", nil); w.Code != http.StatusUnauthorized {
		t.Fatal("anonymous address issuance was allowed")
	}
	a := doJSON(t, h, "GET", path+"?owner=bob", "caller-a", nil)
	b := doJSON(t, h, "GET", path, "caller-b", nil)
	if a.Code != 200 || b.Code != 200 || a.Header().Get("Cache-Control") != "no-store" {
		t.Fatal("verified owners should receive an uncached address")
	}
	for _, tokenResponse := range []struct {
		body map[string]any
		want string
	}{
		{decodeBody(t, a), "alice"}, {decodeBody(t, b), "bob"},
	} {
		token := tokenResponse.body["address"].(string)
		owner, err := h.srv.resolveCalendarAddress(token)
		if err != nil || owner != tokenResponse.want {
			t.Fatalf("address resolved to a different account: %s %v", owner, err)
		}
		sealed, err := base64.RawURLEncoding.DecodeString(strings.TrimPrefix(token, calendarAddressPrefix))
		if err != nil {
			t.Fatal(err)
		}
		sealed[len(sealed)/2] ^= 1
		tampered := calendarAddressPrefix + base64.RawURLEncoding.EncodeToString(sealed)
		if _, err := h.srv.resolveCalendarAddress(tampered); !errors.Is(err, travel.ErrInvalidArguments) {
			t.Fatal("tampered contact returned an account")
		}
	}
	access, err := h.srv.crypto.SealToken("", purposeAccess, []byte(`{"owner":"alice","expiresAt":9999999999}`))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := h.srv.resolveCalendarAddress(calendarAddressPrefix + base64.RawURLEncoding.EncodeToString(access)); !errors.Is(err, travel.ErrInvalidArguments) {
		t.Fatal("an encrypted credential was accepted as a peer address")
	}
	now = now.Add(calendarAddressTTL)
	if _, err := h.srv.resolveCalendarAddress(decodeBody(t, b)["address"].(string)); !errors.Is(err, travel.ErrProposalExpired) {
		t.Fatal("an expired address could start a new coordination")
	}
	if strings.Contains(a.Body.String(), "alice") || strings.Contains(b.Body.String(), "bob") || strings.Contains(h.logs.String(), decodeBody(t, b)["address"].(string)) {
		t.Fatal("the response or service logs exposed identifying material")
	}
}

func TestPostgresCalendarAddressHandoffUsesIndependentVerifiedAccounts(t *testing.T) {
	dsn := os.Getenv("TRAVEL_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("requires dedicated Travel PostgreSQL")
	}
	conn, err := url.Parse(dsn)
	if err != nil || conn.Hostname() != "127.0.0.1" || !strings.HasPrefix(conn.Path, "/travel_eval_") {
		t.Fatal("dedicated loopback travel database required")
	}
	db, err := OpenHarnessDB(dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if err := migrate.Run(db, "../../migrations/harness"); err != nil {
		t.Fatal(err)
	}
	h := newTestHarness(t)
	h.srv.store = NewPostgresStore(db)
	h.srv.domainDB = db
	h.engine = newEngine(h.srv)
	a, err := randomToken(16)
	if err != nil {
		t.Fatal(err)
	}
	b, err := randomToken(16)
	if err != nil {
		t.Fatal(err)
	}
	h.auth("caller-a", a, "author@example.test")
	h.auth("caller-b", b, "peer@example.test")
	h.auth("caller-outsider", "unrelated-account", "other@example.test")
	const base = "/v1/travel/calendar/coordination"
	address := doJSON(t, h, "GET", base+"-address", "caller-b", nil)
	if address.Code != 200 {
		t.Fatal("could not issue recipient address")
	}
	now := time.Now().UTC()
	request := travel.CoordinationRequest{
		PeerAddress: decodeBody(t, address)["address"].(string), IdempotencyKey: "create-original",
		Range: travel.CalendarRange{Start: now.Add(24 * time.Hour).Format(time.RFC3339), End: now.Add(26 * time.Hour).Format(time.RFC3339), Timezone: "Asia/Singapore"},
	}
	w := doJSON(t, h, "POST", base, "caller-a", request)
	if w.Code != 200 {
		t.Fatalf("failed to create coordination from the recipient address: HTTP %d", w.Code)
	}
	payload := decodeBody(t, w)
	path := base + "/" + payload["id"].(string)
	if payload["organizer"] != true || payload["state"] != "awaiting_your_availability" || payload["slot"] != nil {
		t.Fatal("creating a coordination implied calendar consent")
	}
	peer := doJSON(t, h, "GET", path, "caller-b", nil)
	if peer.Code != 200 || decodeBody(t, peer)["organizer"] != false ||
		strings.Contains(peer.Body.String(), a) || strings.Contains(peer.Body.String(), b) {
		t.Fatal("invitation did not project a peer-scoped read")
	}
	if denied := doJSON(t, h, "GET", path, "caller-outsider", nil); denied.Code != 404 {
		t.Fatal("forwarding an invitation disclosed a coordination to an unrelated account")
	}
	h.srv.now = func() time.Time { return now.Add(25 * time.Hour) }
	resume := doJSON(t, h, "POST", base, "caller-a", request)
	if resume.Code != 200 || decodeBody(t, resume)["id"] != payload["id"] {
		t.Fatal("committed request could not be resumed after the address expired")
	}
	fresh := request
	fresh.IdempotencyKey = "try-a-new-request"
	if denied := doJSON(t, h, "POST", base, "caller-a", fresh); denied.Code != 409 {
		t.Fatal("expired address could start a different request")
	}
	store := h.srv.store
	if err := store.ReplaceConnection(t.Context(), b, 0, StoredTokens{
		GoogleSubject: "already-connected", AccessEnc: []byte("fixture"), RefreshEnc: []byte("fixture"),
		TokenType: "Bearer", ExpiresAt: now.Add(time.Hour),
	}); err != nil {
		t.Fatal(err)
	}
	if err := store.CreateState(t.Context(), StateRecord{
		UserID: b, State: "competing-first-connection", RequireDisconnected: true,
		VerifierEnc: []byte("fixture"), ExpiresAt: now.Add(time.Minute),
	}); !errors.Is(err, ErrStaleConnection) {
		t.Fatal("stale first-connection admission could replace an already connected account")
	}
	request.PeerAccountID = "unrelated-account"
	if denied := doJSON(t, h, "POST", base, "caller-a", request); denied.Code != 400 {
		t.Fatal("caller attempted to override the sealed recipient")
	}
}
