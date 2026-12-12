package harness

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"encoding/json"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"
)

// companionFakeRule scripts the answer of one companion store statement.
type companionFakeRule struct {
	match       string
	cols        []string
	rows        [][]driver.Value
	err         error
	affected    int64
	affectedSet bool
}

// companionFakeDriver answers the companion store statements from scripted
// results and records every statement and transaction event, so the lifecycle
// rules can be tested without PostgreSQL.
type companionFakeDriver struct {
	mu      sync.Mutex
	queries []capturedCall
	events  []string
	rules   []companionFakeRule
}

func (d *companionFakeDriver) addRule(rule companionFakeRule) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.rules = append(d.rules, rule)
}

func (d *companionFakeDriver) record(query string, args []driver.NamedValue) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.queries = append(d.queries, capturedCall{query: query, args: args})
}

func (d *companionFakeDriver) event(e string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.events = append(d.events, e)
}

func (d *companionFakeDriver) eventCount(e string) int {
	d.mu.Lock()
	defer d.mu.Unlock()
	count := 0
	for _, value := range d.events {
		if value == e {
			count++
		}
	}
	return count
}

func (d *companionFakeDriver) rule(query string) *companionFakeRule {
	d.mu.Lock()
	defer d.mu.Unlock()
	for i := range d.rules {
		if strings.Contains(query, d.rules[i].match) {
			return &d.rules[i]
		}
	}
	return nil
}

// queriesContaining returns the recorded statements that carry the marker.
func (d *companionFakeDriver) queriesContaining(marker string) []capturedCall {
	d.mu.Lock()
	defer d.mu.Unlock()
	out := []capturedCall{}
	for _, call := range d.queries {
		if strings.Contains(call.query, marker) {
			out = append(out, call)
		}
	}
	return out
}

type companionFakeConn struct{ d *companionFakeDriver }

func (c *companionFakeConn) Prepare(q string) (driver.Stmt, error) {
	return &companionFakeStmt{q: q, d: c.d}, nil
}
func (c *companionFakeConn) Close() error { return nil }
func (c *companionFakeConn) Begin() (driver.Tx, error) {
	c.d.event("begin")
	return &companionFakeTx{d: c.d}, nil
}
func (c *companionFakeConn) BeginTx(context.Context, driver.TxOptions) (driver.Tx, error) {
	c.d.event("begin")
	return &companionFakeTx{d: c.d}, nil
}

func (c *companionFakeConn) QueryContext(_ context.Context, q string, args []driver.NamedValue) (driver.Rows, error) {
	c.d.record(q, args)
	rule := c.d.rule(q)
	if rule == nil {
		if strings.Contains(q, "SELECT generation FROM harness.user_generations") {
			return &fakeRows{cols: []string{"generation"}, rows: [][]driver.Value{{int64(0)}}}, nil
		}
		// The companion write guard asks whether the owner asked for the
		// account deletion. Without a scripted answer the owner may still
		// write.
		if strings.Contains(q, "account_deletion_requests") {
			return &fakeRows{cols: []string{"exists"}, rows: [][]driver.Value{{false}}}, nil
		}
		return &fakeRows{}, nil
	}
	if rule.err != nil {
		return nil, rule.err
	}
	return &fakeRows{cols: rule.cols, rows: rule.rows}, nil
}

func (c *companionFakeConn) ExecContext(_ context.Context, q string, args []driver.NamedValue) (driver.Result, error) {
	c.d.record(q, args)
	rule := c.d.rule(q)
	if rule == nil {
		return driver.RowsAffected(1), nil
	}
	if rule.err != nil {
		return nil, rule.err
	}
	affected := rule.affected
	if !rule.affectedSet {
		affected = 1
	}
	return driver.RowsAffected(affected), nil
}

type companionFakeTx struct{ d *companionFakeDriver }

func (t *companionFakeTx) Commit() error   { t.d.event("commit"); return nil }
func (t *companionFakeTx) Rollback() error { t.d.event("rollback"); return nil }

type companionFakeStmt struct {
	q string
	d *companionFakeDriver
}

func (s *companionFakeStmt) Close() error  { return nil }
func (s *companionFakeStmt) NumInput() int { return -1 }
func (s *companionFakeStmt) Exec([]driver.Value) (driver.Result, error) {
	s.d.record(s.q, nil)
	return driver.RowsAffected(1), nil
}
func (s *companionFakeStmt) Query([]driver.Value) (driver.Rows, error) {
	s.d.record(s.q, nil)
	return &fakeRows{}, nil
}

type companionFakeFactory struct{ d *companionFakeDriver }

func (f companionFakeFactory) Open(string) (driver.Conn, error) {
	return &companionFakeConn{d: f.d}, nil
}

func newCompanionFakeDB(t *testing.T) (*companionFakeDriver, *PostgresStore) {
	t.Helper()
	d := &companionFakeDriver{}
	name := "harness-companion-fake-" + strings.ReplaceAll(t.Name(), "/", "_")
	sql.Register(name, companionFakeFactory{d: d})
	db, err := sql.Open(name, "ignored")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	return d, NewPostgresStore(db)
}

func newCompanionTestCipher(t *testing.T) *Cipher {
	t.Helper()
	cipher, err := NewCipher([]byte("0123456789abcdef0123456789abcdef"))
	if err != nil {
		t.Fatal(err)
	}
	return cipher
}

func newCompanionTestStore(t *testing.T) (*companionFakeDriver, *companionRunStore) {
	t.Helper()
	d, postgres := newCompanionFakeDB(t)
	return d, &companionRunStore{postgres: postgres, cipher: newCompanionTestCipher(t)}
}

var companionTestNow = time.Date(2026, 12, 12, 2, 0, 0, 0, time.UTC)

// TestCompanionClaimFailsRunWithExhaustedAttemptBudget: a run that used up its
// attempt budget is never executed again. It lands in a terminal state instead
// of holding one of the owner's active run slots until it expires.
func TestCompanionClaimFailsRunWithExhaustedAttemptBudget(t *testing.T) {
	d, store := newCompanionTestStore(t)
	d.addRule(companionFakeRule{
		match: "SELECT owner_id, conversation_id, id, message_id, attempts, checkpoint_enc",
		cols:  []string{"owner_id", "conversation_id", "id", "message_id", "attempts", "checkpoint_enc"},
		rows: [][]driver.Value{{
			"owner", "11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222",
			"33333333-3333-3333-3333-333333333333", int64(companionRunMaxAttempts - 1), nil,
		}},
	})

	run, err := store.claim(context.Background(), companionTestNow)
	if err != nil {
		t.Fatalf("claim: %v", err)
	}
	if run != nil {
		t.Fatalf("an exhausted run must not be executed again: %+v", run)
	}
	terminal := d.queriesContaining("attempt_budget")
	if len(terminal) != 1 {
		t.Fatalf("expected the exhausted run to be failed once, got %d statements", len(terminal))
	}
	if !strings.Contains(terminal[0].query, "status='failed'") {
		t.Fatalf("the exhausted run must fail: %q", terminal[0].query)
	}
	if len(d.queriesContaining("SET status='running'")) != 0 {
		t.Fatal("an exhausted run must not be claimed")
	}
	if d.eventCount("commit") != 1 {
		t.Fatalf("the terminal state must be committed: %v", d.events)
	}
}

// TestCompanionClaimRunsRunWithBudgetLeft: a run with budget left is claimed
// and gets a lease that covers its processing.
func TestCompanionClaimRunsRunWithBudgetLeft(t *testing.T) {
	d, store := newCompanionTestStore(t)
	d.addRule(companionFakeRule{
		match: "SELECT owner_id, conversation_id, id, message_id, attempts, checkpoint_enc",
		cols:  []string{"owner_id", "conversation_id", "id", "message_id", "attempts", "checkpoint_enc"},
		rows: [][]driver.Value{{
			"owner", "11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222",
			"33333333-3333-3333-3333-333333333333", int64(1), nil,
		}},
	})

	run, err := store.claim(context.Background(), companionTestNow)
	if err != nil {
		t.Fatalf("claim: %v", err)
	}
	if run == nil {
		t.Fatal("a run with budget left must be claimed")
	}
	if run.attempt != 2 {
		t.Fatalf("the attempt counter must advance, got %d", run.attempt)
	}
	claims := d.queriesContaining("SET status='running'")
	if len(claims) != 1 {
		t.Fatalf("expected one claim statement, got %d", len(claims))
	}
	if len(claims[0].args) < 5 {
		t.Fatalf("the claim must bind the lease: %+v", claims[0].args)
	}
	lease, ok := claims[0].args[4].Value.(time.Time)
	if !ok {
		t.Fatalf("the lease must be bound as a time: %+v", claims[0].args[4])
	}
	if !lease.Equal(companionTestNow.Add(companionRunLease)) {
		t.Fatalf("unexpected lease %s", lease)
	}
}

// TestCompanionLeaseCoversProcessingAndModelTimeout: the lease has to outlive
// the processing budget plus one model request, otherwise a long run is taken
// over while it is still working.
func TestCompanionLeaseCoversProcessingAndModelTimeout(t *testing.T) {
	if companionRunLease <= companionRunTimeout+companionModelTimeout {
		t.Fatalf("the lease %s must be larger than the processing timeout %s plus one model request %s",
			companionRunLease, companionRunTimeout, companionModelTimeout)
	}
}

// TestCompanionReapAbandonedRuns: runs nobody answers anymore are failed with
// a fixed reason and the windows of the reaper are bound, not inlined.
func TestCompanionReapAbandonedRuns(t *testing.T) {
	d, store := newCompanionTestStore(t)
	if err := store.reapAbandoned(context.Background(), companionTestNow); err != nil {
		t.Fatalf("reap: %v", err)
	}
	reaps := d.queriesContaining("failure='abandoned'")
	if len(reaps) != 1 {
		t.Fatalf("expected one reaper statement, got %d", len(reaps))
	}
	if !strings.Contains(reaps[0].query, "status='waiting'") || !strings.Contains(reaps[0].query, "status='running'") {
		t.Fatalf("the reaper must cover waiting and running runs: %q", reaps[0].query)
	}
	args := reaps[0].args
	if len(args) != 3 {
		t.Fatalf("the reaper must bind the two windows: %+v", args)
	}
	wait, ok := args[1].Value.(time.Time)
	if !ok || !wait.Equal(companionTestNow.Add(-companionRunWaitWindow)) {
		t.Fatalf("unexpected wait window: %+v", args[1])
	}
	grace, ok := args[2].Value.(time.Time)
	if !ok || !grace.Equal(companionTestNow.Add(-companionRunLeaseGrace)) {
		t.Fatalf("unexpected lease grace: %+v", args[2])
	}
}

// TestCompanionRenewExtendsTheLease: the lease of a claimed run is extended
// with the claim fence, and a run whose claim is lost is never renewed.
func TestCompanionRenewExtendsTheLease(t *testing.T) {
	d, store := newCompanionTestStore(t)
	run := claimedCompanionRun{
		key:     companionKey{"owner", "11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222"},
		attempt: 2,
	}
	renewed, err := store.renew(context.Background(), run, companionTestNow)
	if err != nil {
		t.Fatalf("renew: %v", err)
	}
	if !renewed {
		t.Fatal("a held claim must be renewed")
	}
	renewals := d.queriesContaining("SET lease_until=")
	if len(renewals) != 1 {
		t.Fatalf("expected one renewal statement, got %d", len(renewals))
	}
	if !strings.Contains(renewals[0].query, "attempts=$4") {
		t.Fatalf("the renewal must be fenced by the claim: %q", renewals[0].query)
	}
	lease, ok := renewals[0].args[5].Value.(time.Time)
	if !ok || !lease.Equal(companionTestNow.Add(companionRunLease)) {
		t.Fatalf("unexpected renewed lease: %+v", renewals[0].args[5])
	}

	d.addRule(companionFakeRule{match: "SET lease_until=", affected: 0, affectedSet: true})
	renewed, err = store.renew(context.Background(), run, companionTestNow)
	if err != nil {
		t.Fatalf("renew: %v", err)
	}
	if renewed {
		t.Fatal("a run whose claim was lost must not be renewed")
	}
}

// TestCompanionLeaseDeadlineReportsLostClaim: a run that another worker owns
// has no lease, so the worker stops.
func TestCompanionLeaseDeadlineReportsLostClaim(t *testing.T) {
	d, store := newCompanionTestStore(t)
	run := claimedCompanionRun{
		key:     companionKey{"owner", "11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222"},
		attempt: 2,
	}
	deadline, err := store.leaseDeadline(context.Background(), run, companionTestNow)
	if err != nil {
		t.Fatalf("lease deadline: %v", err)
	}
	if !deadline.IsZero() {
		t.Fatalf("a run without a claim must report no lease, got %s", deadline)
	}

	d.addRule(companionFakeRule{
		match: "SELECT lease_until FROM harness.companion_runs",
		cols:  []string{"lease_until"},
		rows:  [][]driver.Value{{companionTestNow.Add(companionRunLease)}},
	})
	deadline, err = store.leaseDeadline(context.Background(), run, companionTestNow)
	if err != nil {
		t.Fatalf("lease deadline: %v", err)
	}
	if !deadline.Equal(companionTestNow.Add(companionRunLease)) {
		t.Fatalf("unexpected lease deadline %s", deadline)
	}
}

// TestCompanionMonitorRenewsTheLease: the worker keeps the lease alive while
// it works and stops when the claim is gone.
func TestCompanionMonitorRenewsTheLease(t *testing.T) {
	d, store := newCompanionTestStore(t)
	run := claimedCompanionRun{
		key:     companionKey{"owner", "11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222"},
		attempt: 2,
	}
	srv := &Server{companionRuns: store, now: func() time.Time { return companionTestNow }}
	previous := companionLeaseTick
	companionLeaseTick = 5 * time.Millisecond
	t.Cleanup(func() { companionLeaseTick = previous })

	// Less than half of the lease is left: the lease has to be renewed.
	d.addRule(companionFakeRule{
		match: "SELECT lease_until FROM harness.companion_runs",
		cols:  []string{"lease_until"},
		rows:  [][]driver.Value{{companionTestNow.Add(10 * time.Second)}},
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan struct{})
	go func() {
		srv.monitorCompanionLease(ctx, run, cancel)
		close(done)
	}()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && len(d.queriesContaining("SET lease_until=")) == 0 {
		time.Sleep(5 * time.Millisecond)
	}
	if len(d.queriesContaining("SET lease_until=")) == 0 {
		t.Fatal("a run with less than half of its lease left must be renewed")
	}
	cancel()
	<-done
}

// TestCompanionMonitorStopsWhenTheClaimIsLost: a worker that lost its claim
// stops instead of working on a run another worker owns.
func TestCompanionMonitorStopsWhenTheClaimIsLost(t *testing.T) {
	_, store := newCompanionTestStore(t)
	run := claimedCompanionRun{
		key:     companionKey{"owner", "11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222"},
		attempt: 2,
	}
	srv := &Server{companionRuns: store, now: func() time.Time { return companionTestNow }}
	previous := companionLeaseTick
	companionLeaseTick = 5 * time.Millisecond
	t.Cleanup(func() { companionLeaseTick = previous })

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan struct{})
	go func() {
		srv.monitorCompanionLease(ctx, run, cancel)
		close(done)
	}()
	select {
	case <-ctx.Done():
	case <-time.After(2 * time.Second):
		t.Fatal("the worker must stop when the claim is lost")
	}
	<-done
}

// TestCompanionAppendMessageIsIdempotent: a replayed write stays idempotent
// and never overwrites the stored message.
func TestCompanionAppendMessageIsIdempotent(t *testing.T) {
	d, store := newCompanionTestStore(t)
	owner := "owner"
	conversation := "11111111-1111-1111-1111-111111111111"
	id := "33333333-3333-3333-3333-333333333333"
	sealed, err := store.cipher.Seal(companionMessageAAD(owner, conversation, id, "text"), []byte("hello"))
	if err != nil {
		t.Fatal(err)
	}
	d.addRule(companionFakeRule{
		match: "SELECT text_enc FROM harness.companion_messages",
		cols:  []string{"text_enc"},
		rows:  [][]driver.Value{{sealed}},
	})

	if err := store.appendMessage(context.Background(), owner, conversation, id, "user", "hello", nil, companionTestNow); err != nil {
		t.Fatalf("append: %v", err)
	}
	inserts := d.queriesContaining("INSERT INTO harness.companion_messages")
	if len(inserts) != 1 {
		t.Fatalf("expected one message insert, got %d", len(inserts))
	}
	if !strings.Contains(inserts[0].query, "ON CONFLICT (owner_id, conversation_id, id) DO NOTHING") {
		t.Fatalf("the insert must never overwrite: %q", inserts[0].query)
	}

	err = store.appendMessage(context.Background(), owner, conversation, id, "user", "different", nil, companionTestNow)
	if !errors.Is(err, errCompanionConflict) {
		t.Fatalf("a different text for the same id must stay a conflict, got %v", err)
	}
}

// TestCompanionRunReadsItsMessageByIdentity: a run looks its own user
// message up by identity. The conversation can grow past the context window
// while the run waits in the queue, and the run must not fail because of it.
func TestCompanionRunReadsItsMessageByIdentity(t *testing.T) {
	d, store := newCompanionTestStore(t)
	owner := "owner"
	conversation := "11111111-1111-1111-1111-111111111111"
	id := "33333333-3333-3333-3333-333333333333"
	sealed, err := store.cipher.Seal(companionMessageAAD(owner, conversation, id, "text"), []byte("where am I"))
	if err != nil {
		t.Fatal(err)
	}
	d.addRule(companionFakeRule{
		match: "id::text, role, text_enc, created_at",
		cols:  []string{"id", "role", "text_enc", "created_at"},
		rows:  [][]driver.Value{{id, "user", sealed, companionTestNow}},
	})

	message, err := store.message(context.Background(), owner, conversation, id)
	if err != nil {
		t.Fatalf("message: %v", err)
	}
	if message.Text != "where am I" {
		t.Fatalf("unexpected message text %q", message.Text)
	}
	lookups := d.queriesContaining("conversation_id=$2 AND id=$3")
	if len(lookups) != 1 {
		t.Fatalf("the message must be read by its identity, got %d statements", len(lookups))
	}
	if len(d.queriesContaining("ORDER BY created_at DESC")) != 0 {
		t.Fatal("the run must not look for its message in the newest window")
	}
}

// TestCompanionCreateRunRollsBackTheMessageWhenRejected: a rejected run never
// leaves an unanswered user message in the conversation.
func TestCompanionCreateRunRollsBackTheMessageWhenRejected(t *testing.T) {
	d, store := newCompanionTestStore(t)
	owner := "owner"
	conversation := "11111111-1111-1111-1111-111111111111"
	messageID := "33333333-3333-3333-3333-333333333333"
	sealed, err := store.cipher.Seal(companionMessageAAD(owner, conversation, messageID, "text"), []byte("hello"))
	if err != nil {
		t.Fatal(err)
	}
	d.addRule(companionFakeRule{
		match: "SELECT text_enc FROM harness.companion_messages",
		cols:  []string{"text_enc"},
		rows:  [][]driver.Value{{sealed}},
	})
	d.addRule(companionFakeRule{
		match: "SELECT EXISTS (",
		cols:  []string{"exists"},
		rows:  [][]driver.Value{{false}},
	})
	d.addRule(companionFakeRule{
		match: "SELECT COUNT(*), COUNT(*) FILTER",
		cols:  []string{"total", "active"},
		rows:  [][]driver.Value{{int64(0), int64(companionMaxActiveRuns)}},
	})

	key := companionKey{owner, conversation, "22222222-2222-2222-2222-222222222222"}
	_, err = store.create(context.Background(), key, messageID, "hello", companionTurnContext{}, companionTestNow)
	if !errors.Is(err, errCompanionLimit) {
		t.Fatalf("expected the run to be rejected, got %v", err)
	}
	if d.eventCount("commit") != 0 {
		t.Fatalf("a rejected run must not commit: %v", d.events)
	}
	if d.eventCount("rollback") != 1 {
		t.Fatalf("the message must be rolled back: %v", d.events)
	}
}

// TestCompanionHistorySkipsUnreadableRows: one unreadable row never hides the
// readable messages of the conversation.
func TestCompanionHistorySkipsUnreadableRows(t *testing.T) {
	d, store := newCompanionTestStore(t)
	owner := "owner"
	conversation := "11111111-1111-1111-1111-111111111111"
	sealed, err := store.cipher.Seal(companionMessageAAD(owner, conversation, "readable", "text"), []byte("readable"))
	if err != nil {
		t.Fatal(err)
	}
	d.addRule(companionFakeRule{
		match: "FROM harness.companion_messages",
		cols:  []string{"id", "role", "text_enc", "created_at"},
		rows: [][]driver.Value{
			{"readable", "user", sealed, companionTestNow},
			{"broken", "user", []byte("not a sealed message"), companionTestNow},
		},
	})

	messages, err := store.history(context.Background(), owner, conversation, companionHistoryLimit)
	if err != nil {
		t.Fatalf("history: %v", err)
	}
	if len(messages) != 1 || messages[0].Text != "readable" {
		t.Fatalf("the readable message must survive: %+v", messages)
	}
}

// TestCompanionReadReminderReportsNotFound: a follow-up that does not exist is
// reported as not found, not as a store failure.
func TestCompanionReadReminderReportsNotFound(t *testing.T) {
	d, postgres := newCompanionFakeDB(t)
	cipher := newCompanionTestCipher(t)
	srv := &Server{store: postgres, crypto: cipher, now: func() time.Time { return companionTestNow }}
	d.addRule(companionFakeRule{match: "FROM harness.companion_reminders"})

	if _, err := srv.readCompanionReminder(context.Background(), postgres, "owner", "missing"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound, got %v", err)
	}
}

// TestCompanionAttachmentsAreTruncated: one long attachment is shortened
// instead of filling the whole system prompt.
func TestCompanionAttachmentsAreTruncated(t *testing.T) {
	long := strings.Repeat("x", companionMaxAttachmentRunes+500)
	bounded := boundCompanionAttachments([]string{long, "short"})
	if len(bounded) != 2 {
		t.Fatalf("the attachments must be kept, got %d", len(bounded))
	}
	if len([]rune(bounded[0])) != companionMaxAttachmentRunes {
		t.Fatalf("the attachment must be truncated, got %d runes", len([]rune(bounded[0])))
	}
	if bounded[1] != "short" {
		t.Fatalf("a short attachment must stay untouched, got %q", bounded[1])
	}
	prompt := companionSystemPrompt(companionTurnContext{Attachments: bounded}, nil, nil)
	if strings.Contains(prompt, long) {
		t.Fatal("the prompt must not carry the untruncated attachment")
	}
	if !strings.Contains(prompt, strings.Repeat("x", companionMaxAttachmentRunes)) {
		t.Fatal("the prompt must carry the truncated attachment")
	}
}

// TestCompanionAssistantMessageIDIsStableAndDistinct: the answer of a run is
// stored under an id derived from the run id, never under the run id itself.
func TestCompanionAssistantMessageIDIsStableAndDistinct(t *testing.T) {
	runID := "22222222-2222-2222-2222-222222222222"
	messageID := companionAssistantMessageID(runID)
	if !briefUUID.MatchString(messageID) {
		t.Fatalf("the derived message id must be a valid uuid, got %q", messageID)
	}
	if messageID == runID {
		t.Fatal("the derived message id must not reuse the run id")
	}
	if companionAssistantMessageID(runID) != messageID {
		t.Fatal("the derived message id must be stable for one run")
	}
	if companionAssistantMessageID("33333333-3333-3333-3333-333333333333") == messageID {
		t.Fatal("two runs must not share one message id")
	}
}

// TestCompanionFollowUpCreateUsesServerGeneratedID: a create never takes the
// identifier from the model, so an existing follow-up is never overwritten.
func TestCompanionFollowUpCreateUsesServerGeneratedID(t *testing.T) {
	d, postgres := newCompanionFakeDB(t)
	cipher := newCompanionTestCipher(t)
	srv := &Server{store: postgres, crypto: cipher, now: func() time.Time { return companionTestNow }}
	d.addRule(companionFakeRule{match: "FROM harness.companion_reminders"})

	env := &toolEnv{s: srv, ident: Identity{ID: "owner"}, forModel: true, referenceAt: companionTestNow}
	result, err := toolManageFollowUp.run(context.Background(), env,
		json.RawMessage(`{"action":"create","id":"model-chosen-id","title":"Call the museum","note":"bring the ticket"}`))
	if err != nil {
		t.Fatalf("follow up: %v", err)
	}
	if result.Status != "ok" {
		t.Fatalf("the follow-up must be stored, got %+v", result)
	}
	inserts := d.queriesContaining("INSERT INTO harness.companion_reminders")
	if len(inserts) != 1 {
		t.Fatalf("expected one reminder insert, got %d", len(inserts))
	}
	if !strings.Contains(inserts[0].query, "ON CONFLICT (owner_id,id) DO NOTHING") {
		t.Fatalf("a create must never overwrite: %q", inserts[0].query)
	}
	stored, ok := inserts[0].args[1].Value.(string)
	if !ok {
		t.Fatalf("the reminder id must be bound: %+v", inserts[0].args[1])
	}
	if stored == "model-chosen-id" {
		t.Fatal("the model must not choose the id of a new follow-up")
	}
	if !validCompanionRecordID(stored) {
		t.Fatalf("the generated id must be usable, got %q", stored)
	}
}

// TestCompanionFollowUpCreateUpdatesExistingReminder: a model id that names a
// stored follow-up is an idempotent update of that follow-up.
func TestCompanionFollowUpCreateUpdatesExistingReminder(t *testing.T) {
	d, postgres := newCompanionFakeDB(t)
	cipher := newCompanionTestCipher(t)
	srv := &Server{store: postgres, crypto: cipher, now: func() time.Time { return companionTestNow }}
	sealed, err := cipher.Seal(companionReminderTitleAAD("owner", "model-chosen-id"), []byte("Old title"))
	if err != nil {
		t.Fatal(err)
	}
	d.addRule(companionFakeRule{
		match: "FROM harness.companion_reminders",
		cols:  []string{"id", "title_enc", "note_enc", "due_at", "status", "created_at"},
		rows:  [][]driver.Value{{"model-chosen-id", sealed, nil, nil, "open", companionTestNow}},
	})

	env := &toolEnv{s: srv, ident: Identity{ID: "owner"}, forModel: true, referenceAt: companionTestNow}
	result, err := toolManageFollowUp.run(context.Background(), env,
		json.RawMessage(`{"action":"create","id":"model-chosen-id","title":"New title"}`))
	if err != nil {
		t.Fatalf("follow up: %v", err)
	}
	if result.Status != "ok" {
		t.Fatalf("the follow-up must be stored, got %+v", result)
	}
	inserts := d.queriesContaining("INSERT INTO harness.companion_reminders")
	if len(inserts) != 1 {
		t.Fatalf("expected one reminder write, got %d", len(inserts))
	}
	stored, ok := inserts[0].args[1].Value.(string)
	if !ok || stored != "model-chosen-id" {
		t.Fatalf("the existing follow-up must be updated in place, got %+v", inserts[0].args[1])
	}
}
