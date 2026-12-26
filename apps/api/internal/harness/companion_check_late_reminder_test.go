package harness

import (
	"context"
	"testing"
	"time"
)

// A fixed reminder is the traveler's own promise. When nothing could run it
// in time it is delivered late, never dropped, and the lateness is recorded.
func TestALateFixedReminderIsDeliveredInsteadOfDropped(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	at := f.clock.Add(time.Minute)
	r.Goal = "18:00 去酒店前台取寄存行李"
	r.Reminder = true
	r.Mode, r.At = "once", &at
	var v checkState
	f.check("PUT", "", r, 200, &v)
	if v.Next == nil {
		t.Fatal("the reminder was never scheduled")
	}

	f.clock = at.Add(3 * time.Hour)
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}

	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 1 || feed.Messages[0].Text != r.Goal {
		t.Fatalf("the late reminder was dropped: %+v", feed.Messages)
	}
	stored, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil || stored.Last != "notify" || stored.Enabled || stored.Next != nil {
		t.Fatalf("a one-shot reminder was not finished by its late delivery: %+v %v", stored, err)
	}
	entries := checkTraceEntries(t, f, feed.Messages[0].ID)
	if !hasCheckTrace(entries, "decision", "notify", "this fixed reminder was due 180 minutes ago, past the late window; the traveler asked for it, so it is delivered late instead of being dropped") {
		t.Fatalf("the late delivery left no record: %+v", entries)
	}
}

// Inside the late window nothing changes: the reminder is delivered and no
// lateness is recorded.
func TestAFixedReminderInsideTheLateWindowIsUnchanged(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	at := f.clock.Add(time.Minute)
	r.Goal = "18:00 去酒店前台取寄存行李"
	r.Reminder = true
	r.Mode, r.At = "once", &at
	var v checkState
	f.check("PUT", "", r, 200, &v)

	f.clock = at.Add(90 * time.Minute)
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 1 {
		t.Fatalf("the reminder was not delivered: %+v", feed.Messages)
	}
	// Nothing about lateness is recorded: a reminder inside the window
	// leaves no trace at all.
	var trace []byte
	if err := f.db.QueryRow(`SELECT trace_enc FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, feed.Messages[0].ID).Scan(&trace); err != nil {
		t.Fatal(err)
	}
	if trace != nil {
		t.Fatalf("a reminder inside the window was recorded as late: %s", trace)
	}
}

// A discretionary check that came due while nothing could run it still
// expires: only the traveler's own reminder is made up.
func TestADiscretionaryCheckStillExpiresWhenLate(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	at := f.clock.Add(time.Minute)
	r.Goal = "晚上赶船，算好最迟出发时间"
	r.Reminder = false
	r.Mode, r.At = "once", &at
	var v checkState
	f.check("PUT", "", r, 200, &v)

	f.clock = at.Add(3 * time.Hour)
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 0 {
		t.Fatalf("an expired check reached the traveler: %+v", feed.Messages)
	}
	stored, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil || stored.Last != "expired" {
		t.Fatalf("a late discretionary check did not expire: %+v %v", stored, err)
	}
}
