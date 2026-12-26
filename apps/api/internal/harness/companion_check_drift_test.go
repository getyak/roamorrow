package harness

import (
	"context"
	"strings"
	"testing"
	"time"
)

// A drifting fix flips the stage back and forth. Every observation must still
// land, but the flips must not each buy a wake-up: that is a model call per
// flip and an invitation to interrupt the traveler about nothing.
func TestCompanionCheckDriftCostsOneWakeUpNotOnePerFlip(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Mode = "journey"
	r.At = nil
	r.Clock = "09:00"
	r.Goal = "旅途中注意去码头的时间"
	var v checkState
	f.check("PUT", "", r, 200, &v)

	observe := func(at time.Time, stage string, revision int64) checkState {
		t.Helper()
		f.clock = at
		f.check("POST", "/observe/"+r.ID, map[string]any{
			"revision": revision, "stage": stage, "start": at.Add(-time.Minute),
			"observed": at, "source": "activity",
		}, 204, nil)
		state, err := s.readCheck(ctx, f.owner, r.ID)
		if err != nil {
			t.Fatal(err)
		}
		return state
	}
	wakes := func() int {
		t.Helper()
		var n int
		if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_results WHERE owner_id=$1`, f.owner).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}

	// One real observation, one look at it.
	t0 := f.clock
	state := observe(t0, "walking", v.Revision)
	ts, _ := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet"}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatalf("claim: %v", err)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	if wakes() != 1 {
		t.Fatalf("the first observation did not wake the check: %d", wakes())
	}

	// Drift: three flips inside the debounce window.
	state, err = s.readCheck(ctx, f.owner, r.ID)
	if err != nil {
		t.Fatal(err)
	}
	revision := state.Revision
	var latest checkState
	for i, stage := range []string{"cafe", "walking", "cafe"} {
		latest = observe(t0.Add(time.Duration(i+1)*10*time.Second), stage, revision)
		revision = latest.Revision
		if latest.Observation == nil || latest.Observation.Stage != stage {
			t.Fatalf("flip %d was dropped: %+v", i, latest.Observation)
		}
	}
	if latest.Next == nil || !latest.Next.Equal(t0.Add(checkObservationDebounce)) {
		t.Fatalf("a burst of flips did not collapse into one wake-up: next=%v", latest.Next)
	}
	if latest.PreviousObservation == nil || latest.PreviousObservation.Stage != "walking" {
		t.Fatalf("the flip is not visible to the model: %+v", latest.PreviousObservation)
	}

	// Nothing wakes before the window closes.
	f.clock = t0.Add(30 * time.Second)
	if _, err := s.claimCheck(ctx); err == nil {
		t.Fatal("a flip inside the window bought a wake-up")
	}

	// At the end of the window exactly one look happens, and it sees the
	// newest state rather than the first flip.
	f.clock = t0.Add(checkObservationDebounce)
	ts2, worker := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet"}`))
	s.cfg.DailyBriefWorkerURL = ts2.URL
	c, err = s.claimCheck(ctx)
	if err != nil {
		t.Fatalf("claim after the window: %v", err)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	if body := <-worker.runBody; !strings.Contains(body, `\"stage\":\"cafe\"`) || !strings.Contains(body, `\"stage\":\"walking\"`) {
		t.Fatalf("the wake-up did not see both the newest stage and the flip before it: %s", body)
	}
	if !latest.Reference.Equal(t0) {
		t.Fatalf("jitter moved the reference time the model counts from: %s", latest.Reference)
	}
	if wakes() != 2 {
		t.Fatalf("expected exactly two wake-ups for one real observation plus drift: %d", wakes())
	}

	// A genuine transition later is not delayed by an old window.
	current, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil {
		t.Fatal(err)
	}
	later := observe(t0.Add(10*time.Minute), "transit", current.Revision)
	if later.Next == nil || !later.Next.Equal(t0.Add(10*time.Minute)) {
		t.Fatalf("a real transition was debounced: next=%v", later.Next)
	}
	t.Logf("three flips inside %s cost one wake-up; a transition %s later was not delayed", checkObservationDebounce, 10*time.Minute)
}
