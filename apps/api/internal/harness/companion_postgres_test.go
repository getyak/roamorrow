package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/migrate"
)

// companionMigrations runs the harness migrations once per test binary: the
// DDL is idempotent, and running it again in every test would only add
// contention with the other packages that share the database.
var companionMigrations sync.Once
var companionMigrationsErr error

// companionTestPostgres opens the isolated travel database and applies the
// harness migrations. The test skips when the database is not configured.
func companionTestPostgres(t *testing.T) *sql.DB {
	t.Helper()
	dsn := os.Getenv("TRAVEL_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("requires dedicated Travel PostgreSQL")
	}
	parsed, err := url.Parse(dsn)
	if err != nil || parsed.Hostname() != "127.0.0.1" || !strings.HasPrefix(parsed.Path, "/travel_eval_") {
		t.Fatal("dedicated loopback travel database required")
	}
	db, err := OpenHarnessDB(dsn)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	// The migrations are idempotent, but running DDL while another
	// package works on the same database adds lock contention that the
	// travel coordination test can feel. The schema is only applied when it
	// is not there yet.
	if !companionSchemaReady(t, db) {
		companionMigrations.Do(func() {
			companionMigrationsErr = migrate.Run(db, "../../migrations/harness")
		})
		if companionMigrationsErr != nil {
			t.Fatal(companionMigrationsErr)
		}
	}
	return db
}

// companionSchemaReady reports whether the companion tables are already in
// the database.
func companionSchemaReady(t *testing.T, db *sql.DB) bool {
	t.Helper()
	var ready bool
	if err := db.QueryRow("SELECT to_regclass('harness.companion_owner_sync') IS NOT NULL").Scan(&ready); err != nil {
		t.Fatal(err)
	}
	return ready
}

// companionClearOwner removes the fixtures of one owner from the companion
// tables, so every test run starts from a clean state.
func companionClearOwner(t *testing.T, db *sql.DB, owner string) {
	t.Helper()
	for _, table := range companionOwnerTables {
		if _, err := db.Exec("DELETE FROM harness."+table+" WHERE owner_id=$1", owner); err != nil {
			t.Fatalf("clear %s: %v", table, err)
		}
	}
	if _, err := db.Exec("DELETE FROM harness.account_deletion_requests WHERE user_id=$1", owner); err != nil {
		t.Fatal(err)
	}
}

// TestPostgresCompanionAccountDeletionRemovesTheCompanionRows: the companion
// tables carry no foreign key, so an account deletion has to remove the rows
// of the owner itself. Another account keeps its rows.
func TestPostgresCompanionAccountDeletionRemovesTheCompanionRows(t *testing.T) {
	db := companionTestPostgres(t)
	store := NewPostgresStore(db)
	ctx := context.Background()
	owner := "cc330000-0000-4000-8000-0000000000cc"
	other := "cc330000-0000-4000-8000-0000000000cd"
	now := companionTestNow
	companionClearOwner(t, db, owner)
	companionClearOwner(t, db, other)

	seed := func(id string) {
		t.Helper()
		statements := []struct {
			query string
			args  []any
		}{
			{`INSERT INTO harness.companion_conversations (owner_id,conversation_id,created_at,updated_at)
				VALUES ($1,'11111111-1111-4111-8111-111111111111',$2,$2)`, []any{id, now}},
			{`INSERT INTO harness.companion_messages (owner_id,conversation_id,id,role,text_enc,created_at)
				VALUES ($1,'11111111-1111-4111-8111-111111111111','22222222-2222-4222-8222-222222222222','user',$3,$2)`,
				[]any{id, now, []byte("sealed")}},
			{`INSERT INTO harness.companion_runs (owner_id,conversation_id,id,message_id,status,phase,created_at,updated_at,expires_at)
				VALUES ($1,'11111111-1111-4111-8111-111111111111','33333333-3333-4333-8333-333333333333',
				'22222222-2222-4222-8222-222222222222','queued','queued',$2,$2,$3)`, []any{id, now, now.Add(time.Hour)}},
			{`INSERT INTO harness.companion_notes (owner_id,id,text_enc,tags,created_at,updated_at)
				VALUES ($1,'note-1',$3,'[]',$2,$2)`, []any{id, now, []byte("sealed")}},
			{`INSERT INTO harness.companion_routes (owner_id,id,payload_enc,started_at,updated_at)
				VALUES ($1,'route-1',$3,$2,$2)`, []any{id, now, []byte("sealed")}},
			{`INSERT INTO harness.companion_reminders (owner_id,id,title_enc,created_at,updated_at)
				VALUES ($1,'reminder-1',$3,$2,$2)`, []any{id, now, []byte("sealed")}},
			{`INSERT INTO harness.companion_signals (owner_id,id,kind,payload_enc,started_at,created_at)
				VALUES ($1,'44444444-4444-4444-8444-444444444444','walking',$3,$2,$2)`, []any{id, now, []byte("sealed")}},
			{`INSERT INTO harness.companion_check_devices(owner_id,id,binding,token_hash,token_enc,environment,expires_at)
                VALUES ($1,gen_random_uuid(),gen_random_uuid(),$3,$3,'development',$2)`, []any{id, now, []byte(id)}},
			{`INSERT INTO harness.companion_checks (owner_id,id,conversation_id,revision,settings_enc)
                VALUES ($1,'55555555-5555-4555-8555-555555555555','66666666-6666-4666-8666-666666666666',1,$2)`, []any{id, []byte("sealed")}},
			{`INSERT INTO harness.companion_events (owner_id,id,type,content_enc,dedupe_key,created_at)
				VALUES ($1,'55555555-5555-4555-8555-555555555555','stay',$3,'dedupe-1',$2)`, []any{id, now, []byte("sealed")}},
			{`INSERT INTO harness.companion_check_results (owner_id,check_id,id,revision,occurred_at,outcome)
				VALUES ($1,'55555555-5555-4555-8555-555555555555','77777777-7777-4777-8777-777777777777',1,$2,'notify')`, []any{id, now}},
			{`INSERT INTO harness.companion_check_activities (owner_id,activity_id,check_id,token_hash,token_enc,environment,updated_at)
				VALUES ($1,'88888888-8888-4888-8888-888888888888','55555555-5555-4555-8555-555555555555',$3,$3,'development',$2)`, []any{id, now, []byte(id)}},
		}
		for _, statement := range statements {
			if _, err := db.ExecContext(ctx, statement.query, statement.args...); err != nil {
				t.Fatalf("seed %s: %v", id, err)
			}
		}
	}
	seed(owner)
	seed(other)

	if _, err := store.RequestAccountDeletion(ctx, Identity{ID: owner, Email: "companion@example.test"}, now); err != nil {
		t.Fatalf("request deletion: %v", err)
	}
	for _, table := range companionOwnerTables {
		var remaining int
		if err := db.QueryRowContext(ctx, "SELECT COUNT(*) FROM harness."+table+" WHERE owner_id=$1", owner).Scan(&remaining); err != nil {
			t.Fatalf("count %s: %v", table, err)
		}
		if remaining != 0 {
			t.Fatalf("the deletion left %d rows of %s behind", remaining, table)
		}
		var kept int
		if err := db.QueryRowContext(ctx, "SELECT COUNT(*) FROM harness."+table+" WHERE owner_id=$1", other).Scan(&kept); err != nil {
			t.Fatalf("count %s: %v", table, err)
		}
		if kept == 0 {
			t.Fatalf("the deletion removed the rows of another account in %s", table)
		}
	}
	// The result rows are deliberately not listed: the task they belong to
	// declares the only foreign key in this schema, so deleting the task
	// removes them. Prove that instead of assuming it.
	var results, otherResults int
	if err := db.QueryRowContext(ctx, `SELECT count(*) FROM harness.companion_check_results WHERE owner_id=$1`, owner).Scan(&results); err != nil {
		t.Fatalf("count results: %v", err)
	}
	if results != 0 {
		t.Fatalf("the deletion left %d result rows behind", results)
	}
	if err := db.QueryRowContext(ctx, `SELECT count(*) FROM harness.companion_check_results WHERE owner_id=$1`, other).Scan(&otherResults); err != nil {
		t.Fatalf("count other results: %v", err)
	}
	if otherResults == 0 {
		t.Fatal("the deletion removed the result rows of another account")
	}
}

// TestPostgresCompanionMessagesPageBackThroughTheConversation: the device
// reads its own pages, so a conversation that is longer than one page stays
// readable.
func TestPostgresCompanionMessagesPageBackThroughTheConversation(t *testing.T) {
	db := companionTestPostgres(t)
	store := NewPostgresStore(db)
	ctx := context.Background()
	owner := "cc330000-0000-4000-8000-0000000000ce"
	conversation := "66666666-6666-4666-8666-666666666666"
	cipher := newCompanionTestCipher(t)
	now := companionTestNow
	companionClearOwner(t, db, owner)
	ids := []string{
		"11111111-1111-4111-8111-111111111111",
		"22222222-2222-4222-8222-222222222222",
		"33333333-3333-4333-8333-333333333333",
		"44444444-4444-4444-8444-444444444444",
		"55555555-5555-4555-8555-555555555555",
	}
	for i, id := range ids {
		sealed, err := cipher.Seal(companionMessageAAD(owner, conversation, id, "text"), []byte(fmt.Sprintf("message %d", i)))
		if err != nil {
			t.Fatal(err)
		}
		if _, err := db.ExecContext(ctx, `INSERT INTO harness.companion_messages
			(owner_id,conversation_id,id,role,text_enc,created_at) VALUES ($1,$2,$3,'user',$4,$5)`,
			owner, conversation, id, sealed, now.Add(time.Duration(i)*time.Minute)); err != nil {
			t.Fatal(err)
		}
	}
	runStore := &companionRunStore{postgres: store, cipher: cipher}

	page, cursor, err := runStore.historyPage(ctx, owner, conversation, 2, nil)
	if err != nil {
		t.Fatalf("first page: %v", err)
	}
	if len(page) != 2 || page[0].Text != "message 3" || page[1].Text != "message 4" {
		t.Fatalf("the first page must hold the newest messages, got %+v", page)
	}
	if cursor == nil {
		t.Fatal("the page must carry a cursor")
	}
	older, cursor, err := runStore.historyPage(ctx, owner, conversation, 2, cursor)
	if err != nil {
		t.Fatalf("second page: %v", err)
	}
	if len(older) != 2 || older[0].Text != "message 1" || older[1].Text != "message 2" {
		t.Fatalf("the second page must hold the older messages, got %+v", older)
	}
	last, cursor, err := runStore.historyPage(ctx, owner, conversation, 2, cursor)
	if err != nil {
		t.Fatalf("third page: %v", err)
	}
	if len(last) != 1 || last[0].Text != "message 0" {
		t.Fatalf("the last page must hold the oldest message, got %+v", last)
	}
	if cursor == nil {
		t.Fatal("a page with rows must carry a cursor")
	}
	empty, cursor, err := runStore.historyPage(ctx, owner, conversation, 2, cursor)
	if err != nil {
		t.Fatalf("fourth page: %v", err)
	}
	if len(empty) != 0 {
		t.Fatalf("the conversation is exhausted, got %+v", empty)
	}
	if cursor != nil {
		t.Fatal("an exhausted conversation must not carry a cursor")
	}
}

// TestPostgresCompanionEventFeedPagesOldestFirst: the feed is read oldest
// first and its cursor carries the row identity, so the events of one
// detection pass, which share their created_at, are never skipped.
func TestPostgresCompanionEventFeedPagesOldestFirst(t *testing.T) {
	db := companionTestPostgres(t)
	ctx := context.Background()
	owner := "cc330000-0000-4000-8000-0000000000cf"
	cipher := newCompanionTestCipher(t)
	now := companionTestNow
	companionClearOwner(t, db, owner)
	ids := []string{
		"11111111-1111-4111-8111-111111111111",
		"22222222-2222-4222-8222-222222222222",
		"33333333-3333-4333-8333-333333333333",
	}
	for i, id := range ids {
		raw, err := json.Marshal(companionEventContent{Title: fmt.Sprintf("event %d", i), Body: "body"})
		if err != nil {
			t.Fatal(err)
		}
		sealed, err := cipher.Seal(TokenAAD(owner, "companion-event/"+id), raw)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := db.ExecContext(ctx, `INSERT INTO harness.companion_events
			(owner_id,id,type,content_enc,dedupe_key,created_at) VALUES ($1,$2,'stay',$3,$4,$5)`,
			owner, id, sealed, fmt.Sprintf("dedupe-%d", i), now); err != nil {
			t.Fatal(err)
		}
	}
	h := newTestHarness(t)
	h.srv.store = NewPostgresStore(db)
	h.srv.crypto = cipher
	h.auth("tok", owner, "owner@example.test")

	w := doJSON(t, h, http.MethodGet, "/v1/harness/companion-events?limit=2", "tok", nil)
	if w.Code != http.StatusOK {
		t.Fatalf("unexpected status %d: %s", w.Code, w.Body.String())
	}
	body := decodeBody(t, w)
	events, _ := body["events"].([]any)
	if len(events) != 2 {
		t.Fatalf("expected two events, got %d", len(events))
	}
	first, _ := events[0].(map[string]any)
	second, _ := events[1].(map[string]any)
	if first["id"] != ids[0] || second["id"] != ids[1] {
		t.Fatalf("the feed must be read oldest first, got %v and %v", first["id"], second["id"])
	}
	cursor, _ := body["cursor"].(string)
	if cursor == "" {
		t.Fatal("the page must carry a cursor")
	}

	w = doJSON(t, h, http.MethodGet, "/v1/harness/companion-events?limit=2&since="+cursor, "tok", nil)
	if w.Code != http.StatusOK {
		t.Fatalf("unexpected status %d: %s", w.Code, w.Body.String())
	}
	body = decodeBody(t, w)
	events, _ = body["events"].([]any)
	if len(events) != 1 {
		t.Fatalf("the tied event must not be skipped, got %d events", len(events))
	}
	third, _ := events[0].(map[string]any)
	if third["id"] != ids[2] {
		t.Fatalf("the tied event must be delivered, got %v", third["id"])
	}
}

// TestPostgresCompanionSignalsArePruned: the signals that fell out of the
// detection window are removed, so the tick does not read them again.
func TestPostgresCompanionSignalsArePruned(t *testing.T) {
	db := companionTestPostgres(t)
	ctx := context.Background()
	owner := "cc330000-0000-4000-8000-0000000000d0"
	now := companionTestNow
	companionClearOwner(t, db, owner)
	inside := "77777777-7777-4777-8777-777777777777"
	outside := "88888888-8888-4888-8888-888888888888"
	for _, row := range []struct {
		id      string
		started time.Time
	}{
		{inside, now.Add(-time.Hour)},
		{outside, now.Add(-companionSignalWindow - time.Minute)},
	} {
		if _, err := db.ExecContext(ctx, `INSERT INTO harness.companion_signals
			(owner_id,id,kind,payload_enc,started_at,created_at) VALUES ($1,$2,'walking',$3,$4,$4)`,
			owner, row.id, []byte("sealed"), row.started); err != nil {
			t.Fatal(err)
		}
	}
	if err := pruneCompanionSignals(ctx, NewPostgresStore(db), now); err != nil {
		t.Fatalf("prune: %v", err)
	}
	var kept, removed int
	if err := db.QueryRowContext(ctx, "SELECT COUNT(*) FROM harness.companion_signals WHERE owner_id=$1 AND id=$2",
		owner, inside).Scan(&kept); err != nil {
		t.Fatal(err)
	}
	if err := db.QueryRowContext(ctx, "SELECT COUNT(*) FROM harness.companion_signals WHERE owner_id=$1 AND id=$2",
		owner, outside).Scan(&removed); err != nil {
		t.Fatal(err)
	}
	if kept != 1 {
		t.Fatal("a signal inside the window must survive the prune")
	}
	if removed != 0 {
		t.Fatal("a signal outside the window must be pruned")
	}
}

// TestPostgresCompanionStayStaysOneEventAcrossABucketBoundary: the dedupe
// bucket follows the signal, so one stay that is detected on both sides of a
// bucket boundary stays one event.
func TestPostgresCompanionStayStaysOneEventAcrossABucketBoundary(t *testing.T) {
	db := companionTestPostgres(t)
	ctx := context.Background()
	owner := "cc330000-0000-4000-8000-0000000000d1"
	cipher := newCompanionTestCipher(t)
	companionClearOwner(t, db, owner)
	srv := &Server{store: NewPostgresStore(db), crypto: cipher}
	started := time.Date(2026, 12, 12, 7, 30, 0, 0, time.UTC)
	ended := started.Add(30 * time.Minute)
	signal := companionSignal{
		ID: "99999999-9999-4999-8999-999999999999", Kind: "staying",
		StartedAt: started, EndedAt: &ended, DwellSeconds: int(ended.Sub(started).Seconds()),
	}
	raw, err := json.Marshal(signal)
	if err != nil {
		t.Fatal(err)
	}
	sealed, err := cipher.Seal(TokenAAD(owner, "companion-signal/"+signal.ID), raw)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := db.ExecContext(ctx, `INSERT INTO harness.companion_signals
		(owner_id,id,kind,payload_enc,started_at,ended_at,dwell_seconds,created_at)
		VALUES ($1,$2,'staying',$3,$4,$5,$6,$7)`,
		owner, signal.ID, sealed, started, ended, signal.DwellSeconds, started); err != nil {
		t.Fatal(err)
	}
	// The first detection happens in the bucket of the signal, the second one
	// in the next bucket.
	if err := srv.detectCompanionEvents(ctx, owner, time.Date(2026, 12, 12, 8, 0, 0, 0, time.UTC)); err != nil {
		t.Fatalf("first detection: %v", err)
	}
	if err := srv.detectCompanionEvents(ctx, owner, time.Date(2026, 12, 12, 13, 0, 0, 0, time.UTC)); err != nil {
		t.Fatalf("second detection: %v", err)
	}
	var events int
	if err := db.QueryRowContext(ctx, "SELECT COUNT(*) FROM harness.companion_events WHERE owner_id=$1", owner).Scan(&events); err != nil {
		t.Fatal(err)
	}
	if events != 1 {
		t.Fatalf("one stay must stay one event, got %d", events)
	}
}

func TestPostgresCompanionCancelledRunCannotArchiveReply(t *testing.T) {
	db := companionTestPostgres(t)
	ctx := context.Background()
	owner := "cc330000-0000-4000-8000-0000000000ce"
	companionClearOwner(t, db, owner)
	t.Cleanup(func() { companionClearOwner(t, db, owner) })
	now := companionTestNow
	store := &companionRunStore{postgres: NewPostgresStore(db), cipher: newCompanionTestCipher(t)}
	key := companionKey{owner, "11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222"}
	messageID := "33333333-3333-4333-8333-333333333333"
	if _, err := store.create(ctx, key, messageID, "hello", companionTurnContext{}, now); err != nil {
		t.Fatal(err)
	}
	if _, err := db.ExecContext(ctx, `UPDATE harness.companion_runs
  SET status='running', attempts=1, lease_until=$4
  WHERE owner_id=$1 AND conversation_id=$2 AND id=$3`,
		key.owner, key.conversation, key.id, now.Add(companionRunLease)); err != nil {
		t.Fatal(err)
	}
	claimed := claimedCompanionRun{key: key, messageID: messageID, attempt: 1}

	if _, err := store.cancel(ctx, key, now); err != nil {
		t.Fatal(err)
	}
	if err := store.finish(ctx, claimed, now, "completed", "", &companionResult{Reply: "late reply"}); !errors.Is(err, errCompanionLease) {
		t.Fatalf("stale completion: %v", err)
	}
	messages, _, err := store.historyPage(ctx, owner, key.conversation, 20, nil)
	if err != nil || len(messages) != 1 || messages[0].ID != messageID {
		t.Fatalf("cancelled run contaminated history: %+v, %v", messages, err)
	}
}

func TestPostgresCompanionDeletedOwnerCannotReceiveNewEvent(t *testing.T) {
	db := companionTestPostgres(t)
	ctx := context.Background()
	owner := "cc330000-0000-4000-8000-0000000000cf"
	companionClearOwner(t, db, owner)
	t.Cleanup(func() { companionClearOwner(t, db, owner) })
	now := companionTestNow
	store := NewPostgresStore(db)
	server := &Server{store: store, crypto: newCompanionTestCipher(t)}
	if _, err := store.RequestAccountDeletion(ctx, Identity{ID: owner, Email: "companion-deletion@example.test"}, now); err != nil {
		t.Fatal(err)
	}
	inserted, err := server.insertCompanionEvent(ctx, owner, now, "stay", "Title", "Body", "Place", "key", nil)
	if err != nil || inserted {
		t.Fatalf("late event recreated deleted data: inserted=%t err=%v", inserted, err)
	}
}

func TestPostgresCompanionPrunesExpiredRunWithoutAnotherOwnerRequest(t *testing.T) {
	db := companionTestPostgres(t)
	ctx := context.Background()
	owner := "cc330000-0000-4000-8000-0000000000d0"
	companionClearOwner(t, db, owner)
	t.Cleanup(func() { companionClearOwner(t, db, owner) })
	now := companionTestNow
	store := &companionRunStore{postgres: NewPostgresStore(db), cipher: newCompanionTestCipher(t)}
	key := companionKey{owner, "11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222"}
	messageID := "33333333-3333-4333-8333-333333333333"
	if _, err := store.create(ctx, key, messageID, "hello", companionTurnContext{}, now); err != nil {
		t.Fatal(err)
	}
	if err := store.pruneExpired(ctx, now.Add(companionRunRetention)); err != nil {
		t.Fatal(err)
	}
	var stored bool
	if err := db.QueryRowContext(ctx, `SELECT EXISTS (SELECT 1 FROM harness.companion_runs
  WHERE owner_id=$1 AND conversation_id=$2 AND id=$3)`,
		key.owner, key.conversation, key.id).Scan(&stored); err != nil || stored {
		t.Fatalf("expired run is still stored: exists=%t err=%v", stored, err)
	}
}

func TestPostgresCompanionAccountTimeline(t *testing.T) {
	db := companionTestPostgres(t)
	s := &companionRunStore{postgres: NewPostgresStore(db), cipher: newCompanionTestCipher(t)}
	owner, other := "continuity-test-a", "continuity-test-b"
	for _, o := range []string{owner, other} {
		companionClearOwner(t, db, o)
		defer companionClearOwner(t, db, o)
	}
	ctx := context.Background()
	var wg sync.WaitGroup
	ids := make([]string, 6)
	for i := range ids {
		wg.Add(1)
		go func() {
			defer wg.Done()
			id, err := s.home(ctx, owner)
			if err != nil {
				t.Error(err)
			}
			ids[i] = id
		}()
	}
	wg.Wait()
	for _, id := range ids {
		if id == "" || id != ids[0] {
			t.Fatal("divergent home")
		}
	}
	for i := 0; i < 35; i++ {
		id := fmt.Sprintf("cc330000-0000-4000-8000-%012d", i)
		conv := ids[0]
		if i%2 == 0 {
			conv = "cb330000-0000-4000-8000-0000000000ce"
		}
		if err := s.appendMessage(ctx, owner, conv, id, "user", "example", nil, companionTestNow); err != nil {
			t.Fatal(err)
		}
	}
	a, err := s.timeline(ctx, owner, 0)
	if err != nil || !a.More || len(a.Messages) != 32 {
		t.Fatal(err, len(a.Messages))
	}
	b, err := s.timeline(ctx, owner, a.Cursor)
	if err != nil || b.More || len(b.Messages) != 3 || b.Home != ids[0] {
		t.Fatal(err, len(b.Messages))
	}
	c, err := s.timeline(ctx, other, 0)
	if err != nil || len(c.Messages) != 0 || c.Home == ids[0] {
		t.Fatal("owner isolation", err)
	}
}
