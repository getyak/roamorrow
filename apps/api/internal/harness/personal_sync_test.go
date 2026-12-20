package harness

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"github.com/getyak/solo-compass/api/migrate"
	"github.com/gin-gonic/gin"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"testing"
	"time"
)

func TestPersonalSyncBoundary(t *testing.T) {
	router := gin.New()
	s := NewServer(Config{}, nil, nil)
	s.verifier = &fakeVerifier{}
	s.Register(router)
	w := httptest.NewRecorder()
	router.ServeHTTP(w, httptest.NewRequest(http.MethodPost, "/v1/harness/personal/sync", nil))
	if w.Code != 401 {
		t.Fatalf("anonymous: %d", w.Code)
	}
	for _, input := range []personalSyncRequest{{Domain: "tokens"}, {Domain: "places", Revision: -1}, {Domain: "preferences", Changes: map[string][]byte{"bad": nil}}, {Domain: "trips", Changes: map[string][]byte{"bad": []byte("invalid")}}} {
		if input.valid() {
			t.Fatal("invalid input accepted")
		}
	}
}
func TestPersonalSyncPostgres(t *testing.T) {
	dsn := os.Getenv("PERSONAL_SYNC_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("requires temporary personal_sync_test")
	}
	u, err := url.Parse(dsn)
	if err != nil || u.Hostname() != "127.0.0.1" || u.Path != "/personal_sync_test" {
		t.Fatal("requires isolated loopback test database")
	}
	db, err := OpenHarnessDB(dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if err = migrate.Run(db, "../../migrations/harness"); err != nil {
		t.Fatal(err)
	}
	store := NewPostgresStore(db)
	cipher, _ := NewCipher(bytes.Repeat([]byte{23}, 32))
	ctx := context.Background()
	a, b := "11a00000-0000-4000-8000-000000000001", "11a00000-0000-4000-8000-000000000002"
	for _, id := range []string{a, b} {
		for _, table := range []string{"personal_sync", "account_deletion_requests"} {
			if _, err := db.Exec("DELETE FROM harness."+table+" WHERE user_id=$1", id); err != nil {
				t.Fatal(err)
			}
		}
	}
	server := NewServer(Config{}, store, db)
	server.personalCipher = cipher
	server.verifier = &fakeVerifier{tokens: map[string]Identity{"one": {ID: a}, "two": {ID: b}}}
	router := gin.New()
	server.Register(router)
	call := func(owner, domain string, rev int64, v map[string][]byte) personalSyncResponse {
		t.Helper()
		body, err := json.Marshal(personalSyncRequest{domain, rev, v})
		if err != nil {
			t.Fatal(err)
		}
		req := httptest.NewRequest(http.MethodPost, "/v1/harness/personal/sync", bytes.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+map[string]string{a: "one", b: "two"}[owner])
		w := httptest.NewRecorder()
		router.ServeHTTP(w, req)
		var response personalSyncResponse
		if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &response) != nil {
			t.Fatalf("sync failed: %d", w.Code)
		}
		return response
	}
	for _, domain := range []string{"preferences", "trips", "notes"} {
		if _, err := store.syncPersonal(ctx, a, cipher, personalSyncRequest{Domain: domain, Revision: 7}); !errors.Is(err, errPersonalRollback) {
			t.Fatal("a fresh server must not replace a newer device baseline")
		}
		original := []byte(`{"synthetic":"one"}`)
		if !call(a, domain, 0, map[string][]byte{"one": original}).Applied {
			t.Fatal("first device")
		}
		second := call(a, domain, 0, nil)
		if second.Applied || !bytes.Equal(second.Records["one"], original) {
			t.Fatal("second device restore")
		}
		if !call(a, domain, second.Revision, map[string][]byte{"two": []byte(`true`)}).Applied {
			t.Fatal("second device edit")
		}
		if len(call(a, domain, 1, nil).Records) != 2 {
			t.Fatal("first device restore")
		}
	}
	label := []byte(`{"synthetic":"home-location"}`)
	first := map[string][]byte{"private.home": label}
	if r := call(a, "places", 0, first); !r.Applied || r.Revision != 1 {
		t.Fatal("write")
	}
	if r := call(b, "places", 0, nil); len(r.Records) > 0 || r.Revision != 0 {
		t.Fatal("cross account")
	}
	if r := call(a, "preferences", 0, nil); r.Records["private.home"] != nil {
		t.Fatal("cross domain")
	}
	var payload []byte
	if err = db.QueryRow("SELECT payload FROM harness.personal_sync WHERE domain='places' AND user_id=$1", a).Scan(&payload); err != nil || bytes.Contains(payload, []byte("private.home")) {
		t.Fatal("unencrypted payload")
	}
	if _, err = cipher.Open(TokenAAD(b, "personal/v1/places/1"), payload); err == nil {
		t.Fatal("wrong owner decrypted")
	}
	if r := call(a, "places", 0, nil); r.Applied || !bytes.Equal(r.Records["private.home"], label) {
		t.Fatal("restore")
	}
	if r := call(a, "places", 1, map[string][]byte{"private.home": {}}); !r.Applied {
		t.Fatal("delete")
	}
	if r := call(a, "places", 1, first); r.Applied || r.Records["private.home"] == nil || len(r.Records["private.home"]) != 0 {
		t.Fatal("stale device resurrected home")
	}
	if _, err := store.RequestAccountDeletion(ctx, Identity{ID: a, Email: "synthetic@example.test"}, time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, err := store.syncPersonal(ctx, a, cipher, personalSyncRequest{Domain: "places"}); !errors.Is(err, errAgentMemoryAccountDeleting) {
		t.Fatal("deleted account read")
	}
	var n int
	if err = db.QueryRow("SELECT count(*) FROM harness.personal_sync WHERE user_id=$1", a).Scan(&n); err != nil || n != 0 {
		t.Fatal("deletion retention")
	}
}
