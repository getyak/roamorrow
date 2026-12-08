package harness

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/migrate"
	"github.com/gin-gonic/gin"
)

func TestAgentMemoryDoesNotAcceptUnauthenticatedRequests(t *testing.T) {
	gin.SetMode(gin.TestMode)
	router := gin.New()
	server := NewServer(Config{}, nil, nil)
	server.verifier = &fakeVerifier{}
	server.Register(router)
	response := httptest.NewRecorder()
	router.ServeHTTP(response, httptest.NewRequest(http.MethodPost, "/v1/harness/agent-memory/sync", nil))
	if response.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", response.Code)
	}
}

func TestAgentMemorySyncPostgres(t *testing.T) {
	dsn := os.Getenv("AGENT_MEMORY_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("requires isolated Agent memory test database")
	}
	parsed, err := url.Parse(dsn)
	if err != nil || parsed.Hostname() != "127.0.0.1" || parsed.Path != "/agent_memory_test" {
		t.Fatal("expected isolated loopback Agent memory database")
	}
	db, err := OpenHarnessDB(dsn)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	var name string
	if err := db.QueryRow("SELECT current_database()").Scan(&name); err != nil || name != "agent_memory_test" {
		t.Fatal("expected isolated agent_memory_test database")
	}
	if err := migrate.Run(db, "../../migrations/harness"); err != nil {
		t.Fatal(err)
	}
	store := NewPostgresStore(db)
	cipher, err := NewCipher(bytes.Repeat([]byte{13}, 32))
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	owner := Identity{ID: "a1000000-0000-0000-0000-000000000001", Email: "agent-memory@example.test"}
	other := "a1000000-0000-0000-0000-000000000002"
	for _, id := range []string{owner.ID, other} {
		if _, err := db.Exec("DELETE FROM harness.account_deletion_requests WHERE user_id=$1", id); err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec("DELETE FROM harness.agent_memory_owners WHERE user_id=$1", id); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			for _, table := range []string{"agent_memory_owners", "account_deletion_requests"} {
				if _, err := db.Exec("DELETE FROM harness."+table+" WHERE user_id=$1", id); err != nil {
					t.Error(err)
				}
			}
		})
	}
	sync := func(id string, request agentMemoryRequest) agentMemoryResponse {
		t.Helper()
		result, err := store.syncAgentMemory(ctx, id, cipher, request)
		if err != nil {
			t.Fatal(err)
		}
		return result
	}
	turn := agentMemoryRecord{SessionID: "synthetic-session", TurnID: "a1000000-0000-0000-0000-000000000003",
		Scope: "global", OccurredAt: time.Now().UTC().Truncate(time.Second),
		UserText: "Synthetic preference: small museums"}
	state := sync(owner.ID, agentMemoryRequest{})
	upload := agentMemoryRequest{Generation: state.Generation, Records: []agentMemoryRecord{turn}}
	sync(owner.ID, upload)
	sync(owner.ID, upload)
	restored := sync(owner.ID, agentMemoryRequest{})
	if len(restored.Records) != 1 || restored.Records[0].UserText != turn.UserText {
		t.Fatalf("second device did not get exactly one turn")
	}
	if len(sync(other, agentMemoryRequest{}).Records) != 0 {
		t.Fatal("another account saw the owner's memory")
	}
	server := NewServer(Config{}, store, db)
	server.crypto = cipher
	server.verifier = &fakeVerifier{tokens: map[string]Identity{"owner": owner}}
	router := gin.New()
	server.Register(router)
	request := func(body string) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequest(http.MethodPost, "/v1/harness/agent-memory/sync", bytes.NewBufferString(body))
		req.Header.Set("Authorization", "Bearer owner")
		response := httptest.NewRecorder()
		router.ServeHTTP(response, req)
		return response
	}
	response := request(`{"includeRecords":true}`)
	var payload agentMemoryResponse
	if response.Code != http.StatusOK || json.Unmarshal(response.Body.Bytes(), &payload) != nil ||
		len(payload.Records) != 1 || payload.Records[0].UserText != turn.UserText {
		t.Fatalf("verified HTTP exchange did not restore the turn, status %d", response.Code)
	}
	if response := request(`{"user_id":"` + other + `"}`); response.Code != http.StatusBadRequest {
		t.Fatalf("owner field in request should be rejected, status %d", response.Code)
	}
	var ciphertext []byte
	if err := db.QueryRow("SELECT payload FROM harness.agent_memory_turns WHERE user_id=$1", owner.ID).Scan(&ciphertext); err != nil ||
		bytes.Contains(ciphertext, []byte(turn.UserText)) {
		t.Fatal("memory was not stored as ciphertext")
	}
	sync(owner.ID, agentMemoryRequest{Generation: state.Generation, ForgottenSessions: []string{turn.SessionID}})
	if len(sync(owner.ID, upload).Records) != 0 {
		t.Fatal("old device resurrected a forgotten session")
	}
	cleared := sync(owner.ID, agentMemoryRequest{Generation: state.Generation, ClearTo: "a1000000-0000-0000-0000-000000000004"})
	if cleared.Generation == state.Generation || len(sync(owner.ID, upload).Records) != 0 {
		t.Fatal("old generation was admitted after Forget Me")
	}
	upload.Generation = cleared.Generation
	sync(owner.ID, upload)
	if _, err := store.RequestAccountDeletion(ctx, owner, time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, err := store.syncAgentMemory(ctx, owner.ID, cipher, upload); !errors.Is(err, errAgentMemoryAccountDeleting) {
		t.Fatal("account pending deletion could access or recreate memory")
	}
	if response := request(`{}`); response.Code != http.StatusGone {
		t.Fatalf("pending deletion must invalidate the client's cache, status %d", response.Code)
	}
}
