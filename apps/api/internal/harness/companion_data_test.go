package harness

import (
	"database/sql/driver"
	"net/http"
	"testing"
	"time"
)

// TestCompanionNoteStoresTheServerClock: the row carries the server clock, so
// a device clock that runs ahead can never hide a note from every later sync.
// The instant the device reported stays inside the sealed payload.
func TestCompanionNoteStoresTheServerClock(t *testing.T) {
	d, postgres := newCompanionFakeDB(t)
	h := newTestHarness(t)
	h.srv.store = postgres
	h.srv.now = func() time.Time { return companionTestNow }
	h.auth("tok", "owner", "owner@example.test")

	reported := companionTestNow.Add(48 * time.Hour)
	w := doJSON(t, h, http.MethodPost, "/v1/harness/companion-data/notes", "tok", map[string]any{
		"notes": []any{map[string]any{
			"id": "note-1", "text": "coffee", "updated_at": reported.Format(time.RFC3339),
		}},
	})
	if w.Code != http.StatusOK {
		t.Fatalf("unexpected status %d: %s", w.Code, w.Body.String())
	}
	inserts := d.queriesContaining("INSERT INTO harness.companion_notes")
	if len(inserts) != 1 {
		t.Fatalf("expected one note insert, got %d", len(inserts))
	}
	stored, ok := inserts[0].args[5].Value.(time.Time)
	if !ok || !stored.Equal(companionTestNow) {
		t.Fatalf("the row must carry the server clock, got %+v", inserts[0].args[5])
	}
	sealed, ok := inserts[0].args[2].Value.([]byte)
	if !ok {
		t.Fatalf("the note must be sealed, got %+v", inserts[0].args[2])
	}
	payload, err := h.srv.openCompanionNote("owner", "note-1", sealed)
	if err != nil {
		t.Fatalf("open note: %v", err)
	}
	if payload.Text != "coffee" {
		t.Fatalf("the sealed payload must keep the text, got %q", payload.Text)
	}
	if !payload.UpdatedAt.Equal(reported) {
		t.Fatalf("the sealed payload must keep the instant of the device, got %s", payload.UpdatedAt)
	}

	d.addRule(companionFakeRule{
		match: "FROM harness.companion_notes",
		cols:  []string{"id", "text_enc", "tags", "created_at", "updated_at"},
		rows:  [][]driver.Value{{"note-1", sealed, []byte(`["coffee"]`), companionTestNow, companionTestNow}},
	})
	w = doJSON(t, h, http.MethodGet, "/v1/harness/companion-data/notes", "tok", nil)
	if w.Code != http.StatusOK {
		t.Fatalf("unexpected status %d: %s", w.Code, w.Body.String())
	}
	notes, _ := decodeBody(t, w)["notes"].([]any)
	if len(notes) != 1 {
		t.Fatalf("expected one note, got %d", len(notes))
	}
	note, _ := notes[0].(map[string]any)
	if note["updated_at"] != companionTestNow.Format(time.RFC3339Nano) {
		t.Fatalf("the device must sync on the server clock, got %v", note["updated_at"])
	}
	if note["client_updated_at"] != reported.Format(time.RFC3339Nano) {
		t.Fatalf("the instant of the device must survive, got %v", note["client_updated_at"])
	}
}

// TestCompanionWriteIsRefusedWhileTheAccountIsBeingDeleted: a companion write
// must not recreate the rows the deletion request removed.
func TestCompanionWriteIsRefusedWhileTheAccountIsBeingDeleted(t *testing.T) {
	d, postgres := newCompanionFakeDB(t)
	d.addRule(companionFakeRule{
		match: "account_deletion_requests",
		cols:  []string{"exists"},
		rows:  [][]driver.Value{{true}},
	})
	h := newTestHarness(t)
	h.srv.store = postgres
	h.auth("tok", "owner", "owner@example.test")

	w := doJSON(t, h, http.MethodPost, "/v1/harness/companion-data/notes", "tok", map[string]any{
		"notes": []any{map[string]any{"id": "note-1", "text": "coffee"}},
	})
	if w.Code != http.StatusGone {
		t.Fatalf("a note written after the deletion request must be refused, got %d: %s", w.Code, w.Body.String())
	}
	if len(d.queriesContaining("INSERT INTO harness.companion_notes")) != 0 {
		t.Fatal("the note must not be stored while the account is being deleted")
	}

	w = doJSON(t, h, http.MethodPost, "/v1/harness/companion-data/routes", "tok", map[string]any{
		"routes": []any{map[string]any{"id": "route-1", "title": "walk", "mode": "walk"}},
	})
	if w.Code != http.StatusGone {
		t.Fatalf("a route written after the deletion request must be refused, got %d: %s", w.Code, w.Body.String())
	}
	if len(d.queriesContaining("INSERT INTO harness.companion_routes")) != 0 {
		t.Fatal("the route must not be stored while the account is being deleted")
	}

	w = doJSON(t, h, http.MethodPost, "/v1/harness/companion-events/signals", "tok", map[string]any{
		"signals": []any{map[string]any{
			"id": "11111111-1111-4111-8111-111111111111", "kind": "walking",
			"started_at": companionTestNow.Format(time.RFC3339),
		}},
	})
	if w.Code != http.StatusGone {
		t.Fatalf("a signal uploaded after the deletion request must be refused, got %d: %s", w.Code, w.Body.String())
	}
	if len(d.queriesContaining("INSERT INTO harness.companion_signals")) != 0 {
		t.Fatal("the signal must not be stored while the account is being deleted")
	}
}
