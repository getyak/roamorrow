package harness

import (
	"context"
	"database/sql"
	"strings"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

// A reaction is a decision. "Done" on a message ends the task that message
// was about — the errand is over, so nothing keeps watching it — and says so
// in the conversation. Every other task of the conversation keeps running.
func TestFeedbackDoneRetiresTheTaskItWasGivenOn(t *testing.T) {
	f, bag := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	bag.Goal = "提醒我去酒店前台取寄存行李"
	bag.Mode = "interval"
	bag.Minutes = 30
	bag.At = nil
	bag.Reminder = false
	bag.Notify = true
	var bagState checkState
	f.check("PUT", "", bag, 200, &bagState)

	ferry := bag
	ferry.ID = checkSiblingID
	ferry.Revision = 0
	ferry.Goal = "晚上赶船，算好最迟出发时间"
	ferry.Minutes = 45
	var ferryState checkState
	f.check("PUT", "", ferry, 200, &ferryState)

	f.clock = *bagState.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != bag.ID {
		t.Fatalf("claim: %v %s", err, c.Item.ID)
	}
	if err = s.finishCheck(ctx, c, checkDecision{Outcome: "chat", Message: "行李还在前台，18:00 前记得取。"}); err != nil {
		t.Fatal(err)
	}
	before, err := s.readCheck(ctx, f.owner, bag.ID)
	if err != nil {
		t.Fatal(err)
	}
	if !before.Enabled || before.Next == nil || before.Resolved != nil {
		t.Fatalf("the task was not running before the reaction: %+v", before)
	}

	f.check("PUT", "/feedback/"+c.Lease, map[string]string{"choice": "done"}, 204, nil)

	retired, err := s.readCheck(ctx, f.owner, bag.ID)
	if err != nil || retired.Enabled || retired.Next != nil || retired.Resolved == nil || retired.Resolution != "done" || retired.Revision != before.Revision+1 {
		t.Fatalf("the finished errand is still scheduled: %v %+v", err, retired)
	}
	var due sql.NullTime
	if err = f.db.QueryRow("SELECT due FROM harness.companion_checks WHERE owner_id=$1 AND id=$2", f.owner, bag.ID).Scan(&due); err != nil {
		t.Fatal(err)
	}
	if due.Valid {
		t.Fatalf("a retired task still has a wake-up at %s", due.Time)
	}
	alive, err := s.readCheck(ctx, f.owner, ferry.ID)
	if err != nil || !alive.Enabled || alive.Next == nil || alive.Resolved != nil || alive.Revision != ferryState.Revision {
		t.Fatalf("another task of the conversation was touched: %v %+v", err, alive)
	}

	// The reaction itself is kept, and the retirement is announced once.
	var reaction []byte
	if err = f.db.QueryRow("SELECT feedback_enc FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2", f.owner, c.Lease).Scan(&reaction); err != nil {
		t.Fatal(err)
	}
	if len(reaction) == 0 {
		t.Fatal("the reaction was not kept")
	}
	var feed checkFeed
	f.check("GET", "?conversation="+bag.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 2 {
		t.Fatalf("the retirement was not announced exactly once: %+v", feed.Messages)
	}
	note := feed.Messages[1]
	if note.Check != bag.ID || !strings.Contains(note.Text, bag.Goal) || !strings.Contains(note.Text, "停掉") || !strings.Contains(note.Text, "重新开启") {
		t.Fatalf("the note does not say which task was stopped and how to undo it: %q", note.Text)
	}
	if note.Notify {
		t.Fatal("the note was raised as an alert")
	}
	var outcome, pushState string
	var seen bool
	if err = f.db.QueryRow("SELECT outcome,seen,push_state FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2", f.owner, note.ID).Scan(&outcome, &seen, &pushState); err != nil {
		t.Fatal(err)
	}
	if outcome != "chat" || seen || pushState != "" {
		t.Fatalf("the note is not a plain unread note: outcome=%s seen=%v push=%q", outcome, seen, pushState)
	}

	// The countdown on the lock screen goes away with the task; another
	// task keeps its own.
	if _, _, wanted, err := s.checkActivityWanted(ctx, f.owner, bag.ID, f.clock); err != nil || wanted {
		t.Fatalf("the island still counts down to a finished errand: wanted=%v %v", wanted, err)
	}
	if _, _, wanted, err := s.checkActivityWanted(ctx, f.owner, ferry.ID, f.clock); err != nil || !wanted {
		t.Fatalf("the island lost another task countdown: wanted=%v %v", wanted, err)
	}

	// And it never wakes again on its own.
	f.clock = f.clock.Add(2 * time.Hour)
	next, err := s.claimCheck(ctx)
	if err != nil || next.Item.ID != ferry.ID {
		t.Fatalf("the retired task still wakes: %v %s", err, next.Item.ID)
	}
}

// An alert that was still queued when the traveler said "done" must not go
// out: the advice was for an errand that is over.
func TestFeedbackDoneWithdrawsAnAlertThatWasStillQueued(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	calls := attachCheckAPNs(t, s)
	f.check("PUT", "/devices/"+r.ID, map[string]any{"token": strings.Repeat("a3", 32), "enabled": true, "environment": "development"}, 204, nil)
	r.Goal = "提醒我去酒店前台取寄存行李"
	r.Mode = "interval"
	r.Minutes = 30
	r.At = nil
	r.Reminder = false
	r.Notify = true
	var v checkState
	f.check("PUT", "", r, 200, &v)
	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != r.ID {
		t.Fatalf("claim: %v %s", err, c.Item.ID)
	}
	if err = s.finishCheck(ctx, c, checkDecision{Outcome: "notify", Message: "该出发去码头了。"}); err != nil {
		t.Fatal(err)
	}
	var state, reason string
	if err = f.db.QueryRow("SELECT push_state,push_reason FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2", f.owner, c.Lease).Scan(&state, &reason); err != nil {
		t.Fatal(err)
	}
	if state != "pending" || reason != checkPushQueued {
		t.Fatalf("the alert was not queued: %q %q", state, reason)
	}
	f.check("PUT", "/feedback/"+c.Lease, map[string]string{"choice": "done"}, 204, nil)
	if err = s.deliverCheck(ctx); err != nil {
		t.Fatal(err)
	}
	if err = f.db.QueryRow("SELECT push_state,push_reason FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2", f.owner, c.Lease).Scan(&state, &reason); err != nil {
		t.Fatal(err)
	}
	if state != dailybrief.DeliverySkipped || reason != checkPushSuperseded {
		t.Fatalf("an alert for a finished errand was not withdrawn: %q %q", state, reason)
	}
	if *calls != 0 {
		t.Fatalf("an alert for a finished errand was still sent: %d", *calls)
	}
}

// "Done" retires the task it was given on and nothing else: not a task the
// traveler turned into a fixed reminder, not one that is already retired,
// and no task at all for the reactions that only tell the model how it did.
func TestFeedbackDoneLeavesEverythingElseAlone(t *testing.T) {
	setup := func(t *testing.T) (*dailyBriefPostgresFixture, *Server, checkClaim, checkState) {
		t.Helper()
		f, r := newCheckFixture(t)
		s := f.h.srv
		ctx := context.Background()
		r.Goal = "提醒我去酒店前台取寄存行李"
		r.Mode = "interval"
		r.Minutes = 30
		r.At = nil
		r.Reminder = false
		var v checkState
		f.check("PUT", "", r, 200, &v)
		f.clock = *v.Next
		c, err := s.claimCheck(ctx)
		if err != nil || c.Item.ID != r.ID {
			t.Fatalf("claim: %v %s", err, c.Item.ID)
		}
		if err = s.finishCheck(ctx, c, checkDecision{Outcome: "chat", Message: "行李还在前台。"}); err != nil {
			t.Fatal(err)
		}
		current, err := s.readCheck(ctx, f.owner, r.ID)
		if err != nil {
			t.Fatal(err)
		}
		return f, s, c, current
	}
	messages := func(t *testing.T, f *dailyBriefPostgresFixture, conversation string) int {
		t.Helper()
		var n int
		if err := f.db.QueryRow("SELECT count(*) FROM harness.companion_messages WHERE owner_id=$1 AND conversation_id=$2", f.owner, conversation).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}

	t.Run("fixed reminder", func(t *testing.T) {
		f, s, c, current := setup(t)
		ctx := context.Background()
		// The traveler turns the task into their own fixed reminder.
		fixed := current.checkRule
		fixed.Revision = current.Revision
		fixed.Mode = "once"
		fixed.Reminder = true
		at := f.clock.Add(2 * time.Hour)
		fixed.At = &at
		var after checkState
		f.check("PUT", "", fixed, 200, &after)
		if !after.Reminder || !after.Enabled || after.Next == nil {
			t.Fatalf("the task did not become a fixed reminder: %+v", after)
		}
		f.check("PUT", "/feedback/"+c.Lease, map[string]string{"choice": "done"}, 204, nil)
		kept, err := s.readCheck(ctx, f.owner, current.ID)
		if err != nil || !kept.Enabled || kept.Next == nil || kept.Resolved != nil || kept.Revision != after.Revision {
			t.Fatalf("a fixed reminder was retired by a reaction: %v %+v", err, kept)
		}
		if n := messages(t, f, current.Conversation); n != 1 {
			t.Fatalf("a note was written for a task that was not changed: %d messages", n)
		}
	})

	t.Run("already retired", func(t *testing.T) {
		f, s, c, current := setup(t)
		ctx := context.Background()
		revision := current.Revision
		if _, err := s.applyCheckChange(ctx, f.owner, current.Conversation, checkGoalChange{ID: current.ID, Action: checkActionResolve, Reason: "旅行者说行李已经拿了", Revision: &revision}, false); err != nil {
			t.Fatal(err)
		}
		retired, err := s.readCheck(ctx, f.owner, current.ID)
		if err != nil || retired.Resolved == nil {
			t.Fatalf("the errand was not retired: %v %+v", err, retired)
		}
		f.check("PUT", "/feedback/"+c.Lease, map[string]string{"choice": "done"}, 204, nil)
		again, err := s.readCheck(ctx, f.owner, current.ID)
		if err != nil || again.Revision != retired.Revision || again.Resolution != retired.Resolution || again.Resolved == nil {
			t.Fatalf("a second retirement changed the task: %v %+v", err, again)
		}
		if n := messages(t, f, current.Conversation); n != 1 {
			t.Fatalf("the retirement was announced twice: %d messages", n)
		}
	})

	t.Run("other reactions", func(t *testing.T) {
		f, s, c, current := setup(t)
		ctx := context.Background()
		for _, choice := range []string{"helpful", "bad_time", "less", "late"} {
			f.check("PUT", "/feedback/"+c.Lease, map[string]string{"choice": choice}, 204, nil)
		}
		kept, err := s.readCheck(ctx, f.owner, current.ID)
		if err != nil || !kept.Enabled || kept.Next == nil || kept.Resolved != nil {
			t.Fatalf("a reaction other than done retired the task: %v %+v", err, kept)
		}
		if n := messages(t, f, current.Conversation); n != 1 {
			t.Fatalf("a reaction other than done wrote a note: %d messages", n)
		}
	})
}

// The retirement is the traveler own decision and stays reversible: tapping
// "done" twice says one sentence, and reopening the task brings it back.
func TestFeedbackDoneCanBeUndoneAndIsAnnouncedOnce(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Goal = "提醒我去酒店前台取寄存行李"
	r.Mode = "interval"
	r.Minutes = 30
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)
	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.finishCheck(ctx, c, checkDecision{Outcome: "chat", Message: "行李还在前台。"}); err != nil {
		t.Fatal(err)
	}
	f.check("PUT", "/feedback/"+c.Lease, map[string]string{"choice": "done"}, 204, nil)
	retired, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil || retired.Resolved == nil {
		t.Fatalf("the errand was not retired: %v %+v", err, retired)
	}
	// A second tap is the same decision, not a second one.
	f.check("PUT", "/feedback/"+c.Lease, map[string]string{"choice": "done"}, 204, nil)
	again, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil || again.Revision != retired.Revision || again.Resolved == nil {
		t.Fatalf("a second tap changed the task again: %v %+v", err, again)
	}
	var notes int
	if err = f.db.QueryRow("SELECT count(*) FROM harness.companion_messages WHERE owner_id=$1 AND conversation_id=$2", f.owner, r.Conversation).Scan(&notes); err != nil {
		t.Fatal(err)
	}
	if notes != 2 {
		t.Fatalf("the retirement was announced %d times, want once", notes-1)
	}

	// Reopening the task is the traveler own undo.
	reopened := retired.checkRule
	reopened.Revision = retired.Revision
	reopened.Enabled = true
	var back checkState
	f.check("PUT", "", reopened, 200, &back)
	if !back.Enabled || back.Next == nil || back.Resolved != nil || back.Resolution != "" {
		t.Fatalf("reopening did not bring the task back: %+v", back)
	}
	if !back.Next.After(f.clock) {
		t.Fatalf("the reopened task wakes in the past: %s", back.Next)
	}
}

func TestOldDoneCannotRetireReplacementGoal(t *testing.T) {
	f, r := newCheckFixture(t)
	ctx := context.Background()
	s := f.h.srv
	r.Mode = "interval"
	r.Minutes = 30
	r.At = nil
	var item checkState
	f.check("PUT", "", r, 200, &item)
	f.clock = *item.Next
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.finishCheck(ctx, c, checkDecision{Outcome: "chat", Message: "Get your bag"}); err != nil {
		t.Fatal(err)
	}
	current, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil {
		t.Fatal(err)
	}
	replacement := current.checkRule
	replacement.Goal = "Watch the ferry departure"
	f.check("PUT", "", replacement, 200, &item)
	f.check("PUT", "/feedback/"+c.Lease, map[string]string{"choice": "done"}, 204, nil)
	got, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil || !got.Enabled || got.Revision != item.Revision {
		t.Fatalf("old feedback retired the replacement: %v %+v", err, got)
	}
}
