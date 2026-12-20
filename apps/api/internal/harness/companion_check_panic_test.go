package harness

import (
	"context"
	"testing"
	"time"
)

// A panic inside one wake-up must cost that wake-up only: the worker has no
// other guard, so an uncontained panic takes down the process and every
// other traveler's checks.
func TestCheckPanicCostsOnlyThatWakeUp(t *testing.T) {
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

	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}

	// The first clock read of the run panics; later ones are normal.
	saved := s.now
	first := true
	s.now = func() time.Time {
		if first {
			first = false
			panic("boom")
		}
		return saved()
	}
	s.runOneCheck(ctx, c) // must return
	s.now = saved

	stored, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil {
		t.Fatal(err)
	}
	if stored.Last != "failed" || stored.Failures != 1 {
		t.Fatalf("the contained panic was not recorded as a failure: %+v", stored)
	}
	if stored.Next == nil || !stored.Next.After(f.clock.Add(4*time.Minute)) {
		t.Fatalf("the failed check did not back off: %+v", stored.Next)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 0 {
		t.Fatalf("a panicked wake-up wrote to the conversation: %+v", feed.Messages)
	}
}
