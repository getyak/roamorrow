package harness

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

// A worker that dies mid-wake-up must not deliver later, a replayed request
// must not create a second task, and the surviving worker delivers once.
func TestCompanionCheckSurvivesRestartAndReplay(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	var v checkState
	f.check("PUT", "", r, 200, &v)
	// Replaying the same request cannot bring a second task into being.
	f.check("PUT", "", r, 409, nil)

	f.clock = *v.Next
	first, e := s.claimCheck(ctx)
	if e != nil {
		t.Fatal(e)
	}
	// The worker dies before answering. Its lease lapses and another worker
	// takes the same check over.
	f.clock = f.clock.Add(4 * time.Minute)
	second, e := s.claimCheck(ctx)
	if e != nil || second.Lease == first.Lease {
		t.Fatalf("no takeover after the lease lapsed: %v", e)
	}

	// The dead worker's late decision is refused, not delivered.
	if e = s.finishCheck(ctx, first, checkDecision{Outcome: "notify", Message: "旧的决定"}); !errors.Is(e, dailybrief.ErrStale) {
		t.Fatalf("a late decision was accepted: %v", e)
	}
	if e = s.finishCheck(ctx, second, checkDecision{Outcome: "chat", Message: "新的决定"}); e != nil {
		t.Fatal(e)
	}

	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 1 || feed.Messages[0].Text != "新的决定" {
		t.Fatalf("expected exactly the live worker's message: %+v", feed.Messages)
	}
	var results int
	if e = f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_results WHERE owner_id=$1`, f.owner).Scan(&results); e != nil || results != 1 {
		t.Fatalf("results %d: %v", results, e)
	}
}
