package harness

import (
	"context"
	"database/sql"
	"errors"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

// A push worker can die between claiming a send and hearing back. The send may
// already have reached the device, so it is never replayed — but it must also
// not sit claimed forever: after its own minute the sweep has to call it
// ambiguous, and a later wake-up has to be told the arrival is unknown.
func TestPushWorkerThatDiesMidSendNeverSendsTwice(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	calls, _ := scriptedCheckAPNs(t, s, func(_ int, w http.ResponseWriter) { w.WriteHeader(200) })
	real := s.checkPush
	f.check("PUT", "/devices/"+r.ID, map[string]any{"token": strings.Repeat("a3", 32), "enabled": true, "environment": "development"}, 204, nil)

	r.Mode, r.Minutes, r.At = "interval", 30, nil
	var v checkState
	f.check("PUT", "", r, 200, &v)
	if v.Next == nil {
		t.Fatal("the check was never scheduled")
	}
	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	const words = "最迟 16:55 出发。"
	if err = s.finishCheck(ctx, c, checkDecision{Outcome: "notify", Message: words}); err != nil {
		t.Fatal(err)
	}
	if state, reason, _ := lastPushAttempt(t, f); state != dailybrief.DeliveryPending || reason != checkPushQueued {
		t.Fatalf("the alert was not queued: %q %q", state, reason)
	}

	// The worker claims the send and dies before it hears back.
	s.checkPush = func(context.Context, dailybrief.Delivery) briefPushOutcome { panic("the push worker died") }
	func() {
		defer func() { _ = recover() }()
		_ = s.deliverCheck(ctx)
	}()
	s.checkPush = real
	if state, _, _ := lastPushAttempt(t, f); state != "sending" {
		t.Fatalf("the send was not claimed before the crash: %q", state)
	}

	// Nothing is sent again while the claim is fresh, and nothing is declared
	// ambiguous before its own minute is up.
	if err = s.deliverCheck(ctx); !errors.Is(err, sql.ErrNoRows) {
		t.Fatalf("an abandoned send was picked up again: %v", err)
	}
	if state, _, _ := lastPushAttempt(t, f); state != "sending" {
		t.Fatalf("the send was resolved too early: %q", state)
	}
	if *calls != 0 {
		t.Fatalf("the alert reached the provider %d times", *calls)
	}

	// A minute later the sweep takes over: the send is ambiguous, and it stays
	// that way.
	f.clock = f.clock.Add(time.Minute + time.Second)
	if err = s.deliverCheck(ctx); !errors.Is(err, sql.ErrNoRows) {
		t.Fatalf("an ambiguous send was queued again: %v", err)
	}
	if state, reason, _ := lastPushAttempt(t, f); state != "unknown" || reason != checkPushUnknown {
		t.Fatalf("the abandoned send was not recorded as ambiguous: %q %q", state, reason)
	}
	if *calls != 0 {
		t.Fatalf("the alert was replayed %d times", *calls)
	}

	// The next wake-up is told the truth: the words may already have arrived,
	// and the server will not send them again.
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Items) != 1 || feed.Items[0].Next == nil {
		t.Fatalf("the check did not come back for a second wake-up: %+v", feed.Items)
	}
	f.clock = *feed.Items[0].Next
	ts, w := newScriptedCheckWorker(t, decisionEvent(t, map[string]string{"outcome": "notify", "message": words}))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	c, err = s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	said, ok := checkRunFacts(t, <-w.runBody)["alreadySaid"].([]any)
	if !ok || len(said) != 1 {
		t.Fatalf("the second wake-up cannot see what it already said: %+v", said)
	}
	entry, _ := said[0].(map[string]any)
	if entry["reached"] != true {
		t.Fatalf("an ambiguous send must not be offered for replay: %+v", entry)
	}
	if delivery, _ := entry["delivery"].(string); !strings.Contains(delivery, "may already have reached a device") {
		t.Fatalf("the wake-up was told an arrival nobody knows: %+v", entry)
	}
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 1 || feed.Messages[0].Text != words {
		t.Fatalf("an ambiguous send was replayed: %+v", feed.Messages)
	}
	if *calls != 0 {
		t.Fatalf("the alert reached the provider %d times", *calls)
	}
}

// The island worker can die the same way, holding a claim it will never
// release. Another worker must take the binding over once the lease lapses,
// and must not touch it before that.
func TestIslandWorkerThatDiesMidPushIsRetriedAfterItsLease(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	seen, _ := scriptedActivityAPNs(t, s, func(_ int, w http.ResponseWriter) { w.WriteHeader(200) })
	real := s.checkActivityPush
	var v checkState
	f.check("PUT", "", r, 200, &v)
	f.pinActivity(v.ID, checkActivityTestID, strings.Repeat("a1", 32))
	f.reconcile()
	if len(*seen) != 0 {
		t.Fatalf("unchanged task must not cost a push: %+v", *seen)
	}

	later := v.Next.Add(30 * time.Minute)
	edited := v.checkRule
	edited.At = &later
	f.check("PUT", "", edited, 200, nil)

	// The worker claims the binding and dies mid-push.
	s.checkActivityPush = func(context.Context, checkActivityDelivery) briefPushOutcome { panic("the island worker died") }
	func() {
		defer func() { _ = recover() }()
		_ = s.reconcileCheckActivity(context.Background())
	}()
	s.checkActivityPush = real

	// The claim is abandoned: nothing may be sent until its lease lapses.
	f.reconcile()
	if len(*seen) != 0 {
		t.Fatalf("an abandoned claim was retried at once: %d pushes", len(*seen))
	}
	f.clock = f.clock.Add(time.Minute + time.Second)
	f.reconcile()
	if len(*seen) != 1 {
		t.Fatalf("the island was not retried after the lease lapsed: %d pushes", len(*seen))
	}
	event, state := activityEvent(t, (*seen)[0])
	if event != "update" {
		t.Fatalf("event = %q", event)
	}
	if got, _ := state["checkDate"].(float64); got != float64(later.UTC().Unix()-appleReferenceEpoch) {
		t.Fatalf("checkDate = %v", got)
	}
	// Converged: the retry recorded what the island now shows.
	f.reconcile()
	if len(*seen) != 1 {
		t.Fatalf("a converged island was pushed again: %d pushes", len(*seen))
	}
}
