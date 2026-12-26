package harness

import (
	"context"
	"strings"
	"testing"
	"time"
)

// Editing a task in the app must not make the companion forget. The window
// its next wake-up reads the conversation from is the only place a corrected
// plan or a finished errand becomes visible, so an edit that restarts that
// window hides the traveler's own newest words.
func TestCompanionCheckEditKeepsWhatTheTravelerJustSaid(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Goal = "提醒我去酒店前台取寄存行李"
	r.Mode = "daily"
	r.Clock = "18:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	// The traveler says in chat that the errand is already done.
	if err := s.companionRuns.appendMessage(ctx, f.owner, r.Conversation, checkMessageID(1), "user", "行李我已经拿了", nil, f.clock.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}

	// Then they reword the same task in the app.
	f.clock = f.clock.Add(2 * time.Minute)
	edited := v.checkRule
	edited.Goal = "行李改到 19:00 再取"
	var after checkState
	f.check("PUT", "", edited, 200, &after)

	ts, worker := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet"}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	f.clock = *after.Next
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	if body := <-worker.runBody; !strings.Contains(body, "行李我已经拿了") {
		t.Fatalf("the wake-up after an edit never saw the traveler's own words: %s", body)
	}
}

// "Not today" is a promise about today, not about one wording. Rewording the
// task must not bring the alert back.
func TestCompanionCheckEditKeepsTheTravelersNotToday(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	r.Goal = "晚上赶船，算好最迟出发时间"
	r.Mode = "interval"
	r.Minutes = 1
	r.At = nil
	r.Notify = true
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	ts, _ := newScriptedCheckWorker(t, completeEvent(`{"outcome":"chat","message":"17:40 停止登船，16:50 之前要出门。"}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	v = f.tick(*v.Next)

	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 1 {
		t.Fatalf("the first note was not delivered: %+v", feed.Messages)
	}
	f.check("PUT", "/feedback/"+feed.Messages[0].ID, map[string]string{"choice": "mute_today"}, 204, nil)

	current, err := s.readCheck(context.Background(), f.owner, r.ID)
	if err != nil {
		t.Fatal(err)
	}
	edited := current.checkRule
	edited.Goal = "晚上赶船，重新算一次最迟出发时间"
	var after checkState
	f.check("PUT", "", edited, 200, &after)
	if after.MutedUntil == nil || !after.MutedUntil.After(f.clock) {
		t.Fatalf("the edit dropped the traveler's own not today: %+v", after)
	}

	notify, _ := newScriptedCheckWorker(t, completeEvent(`{"outcome":"notify","message":"现在该出发了。"}`))
	s.cfg.DailyBriefWorkerURL = notify.URL
	v = f.tick(*after.Next)
	if v.Last != "chat" {
		t.Fatalf("an edited check alerted after not today: %s", v.Last)
	}
	if state, reason, _ := lastPushAttempt(t, f); state != "" || reason != checkPushMutedToday {
		t.Fatalf("the muted alert was not recorded as such: state=%q reason=%q", state, reason)
	}
}

// A task the agent retired stays retired when its wording is edited, and keeps
// the reason it was retired for. Turning it back on is the traveler's own
// reopen.
func TestCompanionCheckEditKeepsARetiredTaskRetired(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Goal = "提醒我去酒店前台取寄存行李"
	r.Mode = "daily"
	r.Clock = "18:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	read := v.Revision
	retired, err := s.applyCheckChange(ctx, f.owner, r.Conversation, checkGoalChange{ID: r.ID, Action: checkActionResolve, Reason: "旅行者说行李已经拿了", Revision: &read}, false)
	if err != nil || retired.Resolved == nil || retired.Enabled {
		t.Fatalf("the errand was not retired: %v %+v", err, retired)
	}

	edited := retired.checkRule
	edited.Goal = "行李改到 19:00 再取"
	edited.Enabled = false
	var after checkState
	f.check("PUT", "", edited, 200, &after)
	if after.Enabled || after.Next != nil || after.Resolved == nil || after.Resolution != retired.Resolution {
		t.Fatalf("an edit resurrected a retired task: %+v", after)
	}

	reopened := after.checkRule
	reopened.Enabled = true
	var back checkState
	f.check("PUT", "", reopened, 200, &back)
	if !back.Enabled || back.Next == nil || back.Resolved != nil || back.Resolution != "" {
		t.Fatalf("an explicit reopen did not restart the task: %+v", back)
	}
}
