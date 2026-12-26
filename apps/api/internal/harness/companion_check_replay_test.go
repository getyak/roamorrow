package harness

import (
	"context"
	"testing"
	"time"
)

// Trajectory replay: a signal that repeats, arrives late or stops arriving
// must never turn into a claim about the traveler. A gap is not evidence of
// staying put, and an old sample must not overwrite a newer one.
func TestCompanionCheckIgnoresRepeatedLateAndMissingSignals(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Mode = "journey"
	r.At = nil
	r.Regions = true
	var created checkState
	f.check("PUT", "", r, 200, &created)

	shanghai := checkRegion{"上海", "CN", "Asia/Shanghai"}
	// Every sample belongs to the same stage start, so a later sample is a
	// recheck of this transition rather than a new one.
	start := created.Granted
	observe := func(observed time.Time, stage string, want int) checkState {
		t.Helper()
		current, e := s.readCheck(ctx, f.owner, r.ID)
		if e != nil {
			t.Fatal(e)
		}
		f.check("POST", "/observe/"+r.ID, map[string]any{
			"stage": stage, "start": start, "observed": observed,
			"revision": current.Revision, "region": shanghai, "source": "visit",
		}, want, nil)
		after, e := s.readCheck(ctx, f.owner, r.ID)
		if e != nil {
			t.Fatal(e)
		}
		return after
	}

	first := observe(f.clock, "cafe", 204)
	if first.Observation == nil || first.Observation.Stage != "cafe" {
		t.Fatalf("the first sample was not recorded: %+v", first.Observation)
	}

	// A repeated sample is not new evidence and changes nothing.
	repeat := observe(f.clock, "cafe", 204)
	if repeat.Revision != first.Revision || !repeat.Observation.Observed.Equal(first.Observation.Observed) {
		t.Fatalf("a repeated sample changed the state: %+v", repeat)
	}

	// A newer sample replaces the older one.
	f.clock = f.clock.Add(time.Minute)
	newer := observe(f.clock, "walking", 204)
	if newer.Observation.Stage != "walking" || newer.PreviousObservation == nil || newer.PreviousObservation.Stage != "cafe" {
		t.Fatalf("the transition was not kept: %+v", newer)
	}

	// A late sample that arrives after it must not overwrite it.
	late := observe(f.clock.Add(-30*time.Second), "cafe", 204)
	if late.Revision != newer.Revision || late.Observation.Stage != "walking" {
		t.Fatalf("an out-of-order sample overwrote a newer one: %+v", late)
	}

	// The signal stops for half an hour. The check waits instead of
	// concluding anything, and says nothing.
	f.clock = f.clock.Add(30 * time.Minute)
	waiting := f.tick(f.clock)
	if waiting.Last != "waiting" || !waiting.Waiting || waiting.Next != nil {
		t.Fatalf("a missing signal produced a decision: %+v", waiting)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 0 {
		t.Fatalf("a missing signal reached the traveler: %+v", feed.Messages)
	}

	// The same stage resumes the same transition: the reference time does
	// not restart, so a relative wait is not silently extended.
	resumed := observe(f.clock, "walking", 204)
	if resumed.Waiting || resumed.Next == nil {
		t.Fatalf("the check did not resume: %+v", resumed)
	}
	if !resumed.Reference.Equal(newer.Reference) {
		t.Fatalf("the reference time restarted: %v, want %v", resumed.Reference, newer.Reference)
	}
}
