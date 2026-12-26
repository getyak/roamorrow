package harness

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"testing"
	"time"
)

const (
	checkThirdID                 = "2b7c1d64-9f3a-4c58-8d21-6e0a5b7c9d34"
	checkUnmuteOtherConversation = "11111111-1111-4111-8111-111111111112"
)

// "Not today" is the traveler own promise, and taking it back is their own
// right: the undo clears the mute and nothing else.
func TestUnmuteTakesBackNotTodayForTheConversation(t *testing.T) {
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

	fixed := bag
	fixed.ID = checkThirdID
	fixed.Revision = 0
	fixed.Goal = "18:00 的船"
	fixed.Mode = "once"
	fixed.Reminder = true
	at := f.clock.Add(3 * time.Hour)
	fixed.At = &at
	var fixedState checkState
	f.check("PUT", "", fixed, 200, &fixedState)

	f.clock = *bagState.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != bag.ID {
		t.Fatalf("claim: %v %s", err, c.Item.ID)
	}
	if err = s.finishCheck(ctx, c, checkDecision{Outcome: "chat", Message: "行李还在前台。"}); err != nil {
		t.Fatal(err)
	}
	f.check("PUT", "/feedback/"+c.Lease, map[string]string{"choice": "mute_today"}, 204, nil)

	before := map[string]checkState{}
	for _, id := range []string{bag.ID, ferry.ID, fixed.ID} {
		item, err := s.readCheck(ctx, f.owner, id)
		if err != nil {
			t.Fatal(err)
		}
		before[id] = item
	}
	if before[bag.ID].MutedUntil == nil || !before[bag.ID].MutedUntil.After(f.clock) || before[ferry.ID].MutedUntil == nil {
		t.Fatalf("not today was not applied to the discretionary tasks: %+v %+v", before[bag.ID], before[ferry.ID])
	}
	if before[fixed.ID].MutedUntil != nil {
		t.Fatalf("a fixed reminder was muted: %+v", before[fixed.ID])
	}

	f.check("POST", "/unmute", map[string]string{"conversation": bag.Conversation}, 204, nil)

	for _, id := range []string{bag.ID, ferry.ID} {
		after, err := s.readCheck(ctx, f.owner, id)
		if err != nil {
			t.Fatal(err)
		}
		if after.MutedUntil != nil {
			t.Fatalf("the mute is still there: %+v", after)
		}
		if !after.Enabled || after.Next == nil || after.Resolved != nil {
			t.Fatalf("undoing the mute changed the task itself: %+v", after)
		}
		if !after.Next.Equal(*before[id].Next) {
			t.Fatalf("undoing the mute moved the schedule: %s -> %s", before[id].Next, after.Next)
		}
		if after.Revision != before[id].Revision+1 {
			t.Fatalf("the state changed without a revision: %d -> %d", before[id].Revision, after.Revision)
		}
	}
	kept, err := s.readCheck(ctx, f.owner, fixed.ID)
	if err != nil || kept.Revision != before[fixed.ID].Revision || kept.MutedUntil != nil {
		t.Fatalf("a fixed reminder was touched: %v %+v", err, kept)
	}

	// Undoing is the traveler own action: it writes no note of its own.
	var notes int
	if err = f.db.QueryRow(`SELECT count(*) FROM harness.companion_messages WHERE owner_id=$1 AND conversation_id=$2`, f.owner, bag.Conversation).Scan(&notes); err != nil {
		t.Fatal(err)
	}
	if notes != 1 {
		t.Fatalf("undoing the mute wrote %d messages, want none", notes-1)
	}

	// And the next decision alerts again.
	after, err := s.readCheck(ctx, f.owner, bag.ID)
	if err != nil {
		t.Fatal(err)
	}
	f.clock = *after.Next
	c2, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.finishCheck(ctx, c2, checkDecision{Outcome: "notify", Message: "现在该出发了。"}); err != nil {
		t.Fatal(err)
	}
	var outcome, reason string
	if err = f.db.QueryRow(`SELECT outcome,push_reason FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, c2.Lease).Scan(&outcome, &reason); err != nil {
		t.Fatal(err)
	}
	if outcome != "notify" || reason == checkPushMutedToday {
		t.Fatalf("the mute still holds: outcome=%s reason=%s", outcome, reason)
	}
}

// The undo belongs to one conversation and to one account, and undoing
// nothing changes nothing.
func TestUnmuteIsIdempotentAndStaysInsideItsConversation(t *testing.T) {
	f, mine := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	mine.Goal = "提醒我去酒店前台取寄存行李"
	mine.Mode = "interval"
	mine.Minutes = 30
	mine.At = nil
	mine.Reminder = false
	var mineState checkState
	f.check("PUT", "", mine, 200, &mineState)

	other := mine
	other.ID = checkSiblingID
	other.Revision = 0
	other.Conversation = checkUnmuteOtherConversation
	other.Goal = "在另一段对话里的检查"
	other.Minutes = 20
	var otherState checkState
	f.check("PUT", "", other, 200, &otherState)

	// One message per conversation, each muted on its own.
	f.clock = *otherState.Next
	first, err := s.claimCheck(ctx)
	if err != nil || first.Item.ID != other.ID {
		t.Fatalf("claim: %v %s", err, first.Item.ID)
	}
	if err = s.finishCheck(ctx, first, checkDecision{Outcome: "chat", Message: "另一段对话的笔记。"}); err != nil {
		t.Fatal(err)
	}
	f.check("PUT", "/feedback/"+first.Lease, map[string]string{"choice": "mute_today"}, 204, nil)

	f.clock = *mineState.Next
	second, err := s.claimCheck(ctx)
	if err != nil || second.Item.ID != mine.ID {
		t.Fatalf("claim: %v %s", err, second.Item.ID)
	}
	if err = s.finishCheck(ctx, second, checkDecision{Outcome: "chat", Message: "行李还在前台。"}); err != nil {
		t.Fatal(err)
	}
	f.check("PUT", "/feedback/"+second.Lease, map[string]string{"choice": "mute_today"}, 204, nil)

	f.check("POST", "/unmute", map[string]string{"conversation": mine.Conversation}, 204, nil)
	cleared, err := s.readCheck(ctx, f.owner, mine.ID)
	if err != nil || cleared.MutedUntil != nil {
		t.Fatalf("the mute of this conversation is still there: %v %+v", err, cleared)
	}
	elsewhere, err := s.readCheck(ctx, f.owner, other.ID)
	if err != nil || elsewhere.MutedUntil == nil || !elsewhere.MutedUntil.After(f.clock) {
		t.Fatalf("another conversation was unmuted: %v %+v", err, elsewhere)
	}

	// Undoing it again is the same nothing.
	f.check("POST", "/unmute", map[string]string{"conversation": mine.Conversation}, 204, nil)
	again, err := s.readCheck(ctx, f.owner, mine.ID)
	if err != nil || again.Revision != cleared.Revision || again.MutedUntil != nil {
		t.Fatalf("a second undo changed the task: %v %+v", err, again)
	}

	// Bad input is refused, and a conversation with nothing muted is fine.
	f.check("POST", "/unmute", map[string]string{"conversation": "not-a-uuid"}, 400, nil)
	f.check("POST", "/unmute", map[string]string{"conversation": ""}, 400, nil)
	f.check("POST", "/unmute", map[string]string{"conversation": "9f1c2b3a-4d5e-4f60-8a71-b2c3d4e5f607"}, 204, nil)

	// Another account cannot undo this one.
	res := doJSON(t, f.h, "POST", checkPath+"/unmute", dailyBriefOtherToken, map[string]string{"conversation": other.Conversation})
	if res.Code != 204 {
		t.Fatalf("another account got %d: %s", res.Code, res.Body)
	}
	still, err := s.readCheck(ctx, f.owner, other.ID)
	if err != nil || still.MutedUntil == nil {
		t.Fatalf("another account undid the mute: %v %+v", err, still)
	}
}

// An alert the mute already withdrew is not replayed by the undo: what was
// withdrawn stays withdrawn, and the next decision alerts again.
func TestUnmuteDoesNotReplayAnAlertThatWasAlreadyWithdrawn(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	calls := attachCheckAPNs(t, s)
	f.check("PUT", "/devices/"+r.ID, map[string]any{"token": strings.Repeat("d4", 32), "enabled": true, "environment": "development"}, 204, nil)
	r.Goal = "晚上赶船，算好最迟出发时间"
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
	if err = s.finishCheck(ctx, c, checkDecision{Outcome: "notify", Message: "该出发了。"}); err != nil {
		t.Fatal(err)
	}
	f.check("PUT", "/feedback/"+c.Lease, map[string]string{"choice": "mute_today"}, 204, nil)
	if err = s.deliverCheck(ctx); err != nil {
		t.Fatal(err)
	}
	var state, reason string
	if err = f.db.QueryRow(`SELECT push_state,push_reason FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, c.Lease).Scan(&state, &reason); err != nil {
		t.Fatal(err)
	}
	if state != "skipped" || reason != checkPushMutedToday {
		t.Fatalf("the alert was not withdrawn by the mute: %q %q", state, reason)
	}

	f.check("POST", "/unmute", map[string]string{"conversation": r.Conversation}, 204, nil)

	if err = s.deliverCheck(ctx); !errors.Is(err, sql.ErrNoRows) {
		t.Fatalf("a withdrawn alert came back: %v", err)
	}
	if *calls != 0 {
		t.Fatalf("an alert for a muted errand was sent: %d", *calls)
	}
	if err = f.db.QueryRow(`SELECT push_state,push_reason FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, c.Lease).Scan(&state, &reason); err != nil {
		t.Fatal(err)
	}
	if state != "skipped" || reason != checkPushMutedToday {
		t.Fatalf("the withdrawn alert was judged again: %q %q", state, reason)
	}

	// The next decision alerts again.
	item, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil || item.Next == nil {
		t.Fatalf("the task lost its schedule: %v %+v", err, item)
	}
	f.clock = *item.Next
	c2, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.finishCheck(ctx, c2, checkDecision{Outcome: "notify", Message: "现在该出发了。"}); err != nil {
		t.Fatal(err)
	}
	if err = s.deliverCheck(ctx); err != nil {
		t.Fatal(err)
	}
	if *calls != 1 {
		t.Fatalf("the alert did not come back: %d", *calls)
	}
}

// An alert that is still queued when the mute is undone was decided on a task
// that has changed twice since: it is withdrawn as superseded, not replayed.
func TestUnmuteDoesNotRescueAnAlertThatIsStillQueued(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	calls := attachCheckAPNs(t, s)
	f.check("PUT", "/devices/"+r.ID, map[string]any{"token": strings.Repeat("e5", 32), "enabled": true, "environment": "development"}, 204, nil)
	r.Goal = "晚上赶船，算好最迟出发时间"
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
	if err = s.finishCheck(ctx, c, checkDecision{Outcome: "notify", Message: "该出发了。"}); err != nil {
		t.Fatal(err)
	}
	f.check("PUT", "/feedback/"+c.Lease, map[string]string{"choice": "mute_today"}, 204, nil)
	f.check("POST", "/unmute", map[string]string{"conversation": r.Conversation}, 204, nil)
	if err = s.deliverCheck(ctx); err != nil {
		t.Fatal(err)
	}
	var state, reason string
	if err = f.db.QueryRow(`SELECT push_state,push_reason FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, c.Lease).Scan(&state, &reason); err != nil {
		t.Fatal(err)
	}
	if state != "skipped" || reason != checkPushSuperseded {
		t.Fatalf("an alert decided before the mute was not withdrawn: %q %q", state, reason)
	}
	if *calls != 0 {
		t.Fatalf("an alert decided before the mute was still sent: %d", *calls)
	}
}
