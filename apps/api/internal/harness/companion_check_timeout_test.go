package harness

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// A model that never answers must leave no trace — no result, no message, no
// half-written decision — and the retry must back off instead of hammering a
// provider that is down, which would also keep both workers busy and delay
// other travelers' checks.
func TestCompanionCheckModelTimeoutLeavesNoTraceAndBacksOff(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	var v checkState
	f.check("PUT", "", r, 200, &v)

	hang := make(chan struct{})
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		if req.URL.Path == "/v1/companion/run" {
			<-hang
		}
		w.WriteHeader(http.StatusOK)
	}))
	t.Cleanup(func() { close(hang); ts.Close() })
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatalf("claim: %v", err)
	}
	run, cancel := context.WithTimeout(ctx, 200*time.Millisecond)
	err = s.runCheck(run, c)
	cancel()
	if err == nil {
		t.Fatal("a model that never answered still produced a decision")
	}
	state, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil {
		t.Fatal(err)
	}
	if state.Revision != c.Item.Revision || state.Last != "" || state.Next == nil || !state.Next.Equal(*v.Next) {
		t.Fatalf("the failed run changed the task: %+v", state)
	}
	var results int
	if err = f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_results WHERE owner_id=$1`, f.owner).Scan(&results); err != nil {
		t.Fatal(err)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if results != 0 || len(feed.Messages) != 0 {
		t.Fatalf("a failed run left a trace: results=%d messages=%+v", results, feed.Messages)
	}

	// The failure is recorded and the next attempt moves out.
	failed := func() checkState {
		t.Helper()
		// A model that never answered is an outage, not a verdict on this
		// check: it must never count towards giving up.
		s.recordCheckFailure(ctx, c, errModel)
		state, err := s.readCheck(ctx, f.owner, r.ID)
		if err != nil {
			t.Fatal(err)
		}
		if state.Last != "failed" || state.LastAt == nil {
			t.Fatalf("the failure is not visible: %+v", state)
		}
		if _, err := s.claimCheck(ctx); err == nil {
			t.Fatal("a failed check was retried immediately")
		}
		return state
	}
	first := s.now()
	state = failed()
	if state.Failures != 1 || state.Next == nil || !state.Next.Equal(first.Add(5*time.Minute)) {
		t.Fatalf("first retry: failures=%d next=%v", state.Failures, state.Next)
	}
	// Each further failure doubles the spacing up to thirty minutes.
	for i, want := range []time.Duration{10 * time.Minute, 20 * time.Minute, 30 * time.Minute, 30 * time.Minute} {
		f.clock = *state.Next
		c, err = s.claimCheck(ctx)
		if err != nil {
			t.Fatalf("claim %d: %v", i, err)
		}
		at := s.now()
		state = failed()
		if state.Failures != i+2 || state.Next == nil || !state.Next.Equal(at.Add(want)) {
			t.Fatalf("retry %d: failures=%d next=%v want +%s", i, state.Failures, state.Next, want)
		}
	}

	// A real decision clears the count, so the next failure starts over.
	f.clock = *state.Next
	c, err = s.claimCheck(ctx)
	if err != nil {
		t.Fatalf("claim: %v", err)
	}
	ts2, _ := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet"}`))
	s.cfg.DailyBriefWorkerURL = ts2.URL
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	recovered, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil {
		t.Fatal(err)
	}
	if recovered.Failures != 0 || recovered.Last != "quiet" {
		t.Fatalf("a decision did not clear the failure count: %+v", recovered)
	}
	t.Logf("a hung model wrote nothing; retries moved out 5, 10, 20, 30, 30 minutes and reset after a decision")
}
