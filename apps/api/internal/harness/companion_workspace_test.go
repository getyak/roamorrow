package harness

import (
	"bytes"
	"context"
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

func TestCompanionWorkspaceRequiresAuthentication(t *testing.T) {
	router := gin.New()
	server := NewServer(Config{}, nil, nil)
	server.verifier = &fakeVerifier{}
	server.Register(router)
	response := httptest.NewRecorder()
	router.ServeHTTP(response, httptest.NewRequest(http.MethodPost, "/v1/harness/companion-workspace/sync", nil))
	if response.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", response.Code)
	}
}

func TestCompanionWorkspaceInputValidation(t *testing.T) {
	input := workspaceRequest{
		DeviceID:   "1D111111-1111-4111-8111-111111111111",
		Generation: agentMemoryInitial,
	}
	turn := workspaceTurn{
		ID:            "3b111111-1111-4111-8111-111111111111",
		OccurredAt:    time.Date(2026, 12, 3, 0, 0, 0, 0, time.UTC),
		UserText:      "Walk near the park",
		AssistantText: "Here is a park to visit.",
		Places:        []workspacePlace{{ID: "park", Name: "Park", Latitude: 1, Longitude: 2}},
	}
	turns := []workspaceTurn{turn}
	input.Turns = &turns
	if !input.valid() || input.DeviceID != "1d111111-1111-4111-8111-111111111111" {
		t.Fatal("valid input was rejected")
	}
	turns[0].Places[0].Latitude = 91
	if input.valid() {
		t.Fatal("accepted a place outside the map coordinate bounds")
	}
	turns[0].Places[0].Latitude = 1
	turns = append(turns, turn)
	if input.valid() {
		t.Fatal("accepted duplicate turn IDs")
	}
	turns = turns[:1]
	input.Generation = ""
	if input.valid() {
		t.Fatal("accepted an upload without a known generation")
	}
}

func TestCompanionWorkspacePostgres(t *testing.T) {
	dsn := os.Getenv("COMPANION_WORKSPACE_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("requires isolated workspace test database")
	}
	parsed, err := url.Parse(dsn)
	if err != nil || parsed.Hostname() != "127.0.0.1" || parsed.Path != "/companion_workspace_test" {
		t.Fatal("expected isolated loopback workspace test database")
	}
	db, err := OpenHarnessDB(dsn)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if err := migrate.Run(db, "../../migrations/harness"); err != nil {
		t.Fatal(err)
	}
	store := NewPostgresStore(db)
	cipher, err := NewCipher(bytes.Repeat([]byte{31}, 32))
	if err != nil {
		t.Fatal(err)
	}

	ctx := context.Background()
	const owner = "aa110000-0000-4000-8000-000000000011"
	const other = "aa110000-0000-4000-8000-000000000012"
	const phone = "aa110000-0000-4000-8000-000000000013"
	const mac = "aa110000-0000-4000-8000-000000000014"
	const cleared = "aa110000-0000-4000-8000-000000000015"
	for _, id := range []string{owner, other} {
		for _, query := range []string{
			"DELETE FROM harness.companion_workspace_owners WHERE user_id=$1",
			"DELETE FROM harness.account_deletion_requests WHERE user_id=$1",
		} {
			if _, err := db.Exec(query, id); err != nil {
				t.Fatal(err)
			}
		}
	}

	sync := func(id string, input workspaceRequest) workspaceResponse {
		t.Helper()
		if !input.valid() {
			t.Fatal("invalid test input")
		}
		receipt, err := store.syncCompanionWorkspace(ctx, id, cipher, input)
		if err != nil {
			t.Fatal(err)
		}
		return receipt
	}

	first := sync(owner, workspaceRequest{DeviceID: phone})
	turns := []workspaceTurn{{
		ID: "aa110000-0000-4000-8000-000000000016", OccurredAt: time.Now().UTC(),
		UserText: "Where can I walk?", AssistantText: "Try the park.",
		Places: []workspacePlace{{ID: "park", Name: "Park", Latitude: 1, Longitude: 2}},
	}}
	upload := workspaceRequest{DeviceID: phone, Generation: first.Generation, Turns: &turns}
	if receipt := sync(owner, upload); !receipt.Applied || len(receipt.Turns) != 1 {
		t.Fatal("expected a single committed turn")
	}
	if receipt := sync(owner, workspaceRequest{DeviceID: mac}); len(receipt.Turns) != 1 ||
		receipt.Turns[0].AssistantText != turns[0].AssistantText || len(receipt.Turns[0].Places) != 1 ||
		receipt.Turns[0].Places[0] != turns[0].Places[0] {
		t.Fatal("same account on a different installation did not receive conversation and map pin")
	}
	if receipt := sync(other, workspaceRequest{DeviceID: mac}); len(receipt.Turns) != 0 {
		t.Fatal("another account received private travel data")
	}

	clear := workspaceRequest{DeviceID: mac, Generation: first.Generation, ClearTo: cleared}
	for i := 0; i < 2; i++ {
		if receipt := sync(owner, clear); !receipt.Applied || receipt.Generation != cleared || len(receipt.Turns) != 0 {
			t.Fatal("erase did not apply or replay safely")
		}
	}
	if receipt := sync(owner, upload); receipt.Applied || len(receipt.Turns) != 0 {
		t.Fatal("an old device restored its snapshot after cloud erase")
	}
	if _, err := store.RequestAccountDeletion(ctx, Identity{ID: owner, Email: "workspace@example.test"}, time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, err := store.syncCompanionWorkspace(ctx, owner, cipher, workspaceRequest{DeviceID: mac}); !errors.Is(err, errAgentMemoryAccountDeleting) {
		t.Fatal("an account pending deletion could still sync")
	}
}
