package harness

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// A check whose own answer keeps being unusable must stop instead of
// retrying forever, and say so once in the conversation. The message is a
// note, never an alert: it accounts for a broken promise, it does not
// interrupt for one.
func TestCompanionCheckGivesUpOnItsOwnUndecidableRunsAndSaysSo(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Goal = "在咖啡馆专注时别打扰我"
	r.Mode = "daily"
	r.Clock = "15:00"
	r.At = nil
	r.Reminder = false
	r.Locale = "zh-Hans"
	var v checkState
	f.check("PUT", "", r, 200, &v)

	// The model answers every time, and the answer can never be used.
	ts, _ := newScriptedCheckWorker(t, completeEvent("这不是 JSON"))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

	var feed checkFeed
	for i := 1; i <= checkGiveUpAfter; i++ {
		state, err := s.readCheck(ctx, f.owner, r.ID)
		if err != nil {
			t.Fatal(err)
		}
		if state.Next == nil {
			t.Fatalf("run %d: the check stopped before it said so: %+v", i, state)
		}
		f.clock = *state.Next
		c, err := s.claimCheck(ctx)
		if err != nil {
			t.Fatalf("claim %d: %v", i, err)
		}
		s.runOneCheck(ctx, c)

		after, err := s.readCheck(ctx, f.owner, r.ID)
		if err != nil {
			t.Fatal(err)
		}
		if after.Undecidable != i {
			t.Fatalf("run %d: undecidable=%d", i, after.Undecidable)
		}
		f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
		if i < checkGiveUpAfter {
			if !after.Enabled || len(feed.Messages) != 0 {
				t.Fatalf("run %d gave up too early: %+v %+v", i, after, feed.Messages)
			}
			continue
		}
		if after.Enabled || after.Next != nil || after.Resolution != "gave_up" || after.Last != "gave_up" || after.Resolved == nil {
			t.Fatalf("the check did not retire: %+v", after)
		}
		if len(feed.Messages) != 1 {
			t.Fatalf("the traveler was not told exactly once: %+v", feed.Messages)
		}
		if feed.Messages[0].Text != "这项检查我试了几次都没能得出结论，已经暂停，不再自动重试。你可以在任务里重新开启。" {
			t.Fatalf("unexpected message: %q", feed.Messages[0].Text)
		}
		if feed.Messages[0].Notify {
			t.Fatalf("an account of a failure was raised as an alert: %+v", feed.Messages[0])
		}
	}

	// It never wakes again on its own.
	f.clock = f.clock.Add(24 * time.Hour)
	if _, err := s.claimCheck(ctx); err == nil {
		t.Fatal("a retired check was claimed again")
	}
	// The record says why, and keeps no alert state.
	var lease, outcome, pushState string
	var seen bool
	if err := f.db.QueryRow(`SELECT id::text,outcome,push_state,seen FROM harness.companion_check_results WHERE owner_id=$1 ORDER BY occurred_at DESC LIMIT 1`, f.owner).Scan(&lease, &outcome, &pushState, &seen); err != nil {
		t.Fatal(err)
	}
	if outcome != "failed" || seen || pushState != "" {
		t.Fatalf("unexpected result row: outcome=%s push=%s seen=%v", outcome, pushState, seen)
	}
	found := false
	for _, entry := range checkTraceEntries(t, f, lease) {
		if entry.Name == "decision" && entry.Status == "gave_up" {
			found = true
		}
	}
	if !found {
		t.Fatal("the decision to stop was not recorded in the trace")
	}
}

// An unreachable model says nothing about any single check. Giving up on it
// would pause every traveler's checks at once during one outage.
func TestCompanionCheckNeverGivesUpBecauseTheModelWasDown(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Goal = "在咖啡馆专注时别打扰我"
	r.Mode = "daily"
	r.Clock = "15:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	down := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
	}))
	t.Cleanup(down.Close)
	s.cfg.DailyBriefWorkerURL = down.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

	for i := 1; i <= checkGiveUpAfter+2; i++ {
		state, err := s.readCheck(ctx, f.owner, r.ID)
		if err != nil {
			t.Fatal(err)
		}
		f.clock = *state.Next
		c, err := s.claimCheck(ctx)
		if err != nil {
			t.Fatalf("claim %d: %v", i, err)
		}
		s.runOneCheck(ctx, c)
	}
	state, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil {
		t.Fatal(err)
	}
	if !state.Enabled || state.Undecidable != 0 || state.Failures != checkGiveUpAfter+2 || state.Resolution != "" {
		t.Fatalf("an outage retired a check: %+v", state)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 0 {
		t.Fatalf("an outage wrote to the conversation: %+v", feed.Messages)
	}

	// A real decision clears both counts.
	f.clock = *state.Next
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	ts, _ := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet"}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	recovered, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil {
		t.Fatal(err)
	}
	if recovered.Failures != 0 || recovered.Undecidable != 0 || recovered.Last != "quiet" {
		t.Fatalf("a decision did not clear the counts: %+v", recovered)
	}
}

// The sentence is written in the traveler's own language, and falls back to
// English rather than inventing one.
func TestCheckGaveUpMessageSpeaksTheTravelersLanguage(t *testing.T) {
	if got := checkGaveUpMessage("zh-Hans"); !strings.HasPrefix(got, "这项检查") {
		t.Fatalf("zh: %q", got)
	}
	if got := checkGaveUpMessage("zh-Hant"); !strings.HasPrefix(got, "这项检查") {
		t.Fatalf("zh-Hant: %q", got)
	}
	if got := checkGaveUpMessage("en"); !strings.HasPrefix(got, "I tried a few times") {
		t.Fatalf("en: %q", got)
	}
	if got := checkGaveUpMessage(""); !strings.HasPrefix(got, "I tried a few times") {
		t.Fatalf("empty locale: %q", got)
	}
}

// A model that has started answering badly retires one task at a time: two
// tasks that fail together must not both disappear in the same minute, and
// the second still retires once the window has passed.
func TestCompanionCheckRetiresOneTaskAtATime(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Goal = "在咖啡馆专注时别打扰我"
	r.Mode = "daily"
	r.Clock = "15:00"
	r.At = nil
	r.Reminder = false
	second := r
	second.ID = checkSiblingID
	var first, other checkState
	f.check("PUT", "", r, 200, &first)
	f.check("PUT", "", second, 200, &other)

	ts, _ := newScriptedCheckWorker(t, completeEvent("这不是 JSON"))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

	for i := 1; i <= checkGiveUpAfter; i++ {
		// Both tasks are due at the same moment; move the clock to it.
		for _, id := range []string{r.ID, second.ID} {
			state, err := s.readCheck(ctx, f.owner, id)
			if err != nil {
				t.Fatal(err)
			}
			if state.Next != nil && state.Next.After(f.clock) {
				f.clock = *state.Next
			}
		}
		for claimed := 0; claimed < 2; claimed++ {
			c, err := s.claimCheck(ctx)
			if err != nil {
				t.Fatalf("round %d claim %d: %v", i, claimed, err)
			}
			s.runOneCheck(ctx, c)
		}
	}

	states := []checkState{}
	for _, id := range []string{r.ID, second.ID} {
		state, err := s.readCheck(ctx, f.owner, id)
		if err != nil {
			t.Fatal(err)
		}
		states = append(states, state)
	}
	retired, waiting := 0, 0
	for _, state := range states {
		if !state.Enabled && state.Resolution == "gave_up" {
			retired++
			continue
		}
		if state.Enabled && state.Undecidable >= checkGiveUpAfter && state.Next != nil {
			waiting++
		}
	}
	if retired != 1 || waiting != 1 {
		t.Fatalf("two tasks retired in the same minute: %+v", states)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 1 {
		t.Fatalf("expected exactly one note: %+v", feed.Messages)
	}

	// The one that waited still retires once the window has passed.
	for _, state := range states {
		if !state.Enabled {
			continue
		}
		f.clock = *state.Next
		c, err := s.claimCheck(ctx)
		if err != nil {
			t.Fatal(err)
		}
		s.runOneCheck(ctx, c)
		final, err := s.readCheck(ctx, f.owner, state.ID)
		if err != nil {
			t.Fatal(err)
		}
		if final.Enabled || final.Resolution != "gave_up" {
			t.Fatalf("the waiting task never retired: %+v", final)
		}
	}
}
