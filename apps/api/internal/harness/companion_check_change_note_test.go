package harness

import (
	"context"
	"encoding/json"
	"strconv"
	"strings"
	"testing"
	"time"
)

// A wake-up that retires another task of this conversation and then stays
// quiet must still leave a note: a task that disappears without a word is a
// promise withdrawn without notice.
func TestWakeUpThatRetiresATaskSaysSoInTheConversation(t *testing.T) {
	f, bag := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	bag.Goal = "提醒我去酒店前台取寄存行李"
	bag.Mode = "daily"
	bag.Clock = "18:00"
	bag.At = nil
	bag.Reminder = false
	var bagState checkState
	f.check("PUT", "", bag, 200, &bagState)

	ferry := bag
	ferry.ID = checkSiblingID
	ferry.Revision = 0
	ferry.Goal = "晚上赶船，算好最迟出发时间"
	ferry.Clock = "17:00"
	var ferryState checkState
	f.check("PUT", "", ferry, 200, &ferryState)

	ts, _ := newScriptedCheckWorker(t,
		manageEvent(t, s, f.owner, bag.ID, "call-1", `"action":"resolve","reason":"旅行者说行李已经拿了"`),
		completeEvent(`{"outcome":"quiet"}`),
	)
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

	f.clock = *ferryState.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != ferry.ID {
		t.Fatalf("claim %v %s", err, c.Item.ID)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}

	var feed checkFeed
	f.check("GET", "?conversation="+bag.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 1 {
		t.Fatalf("the retirement was not announced exactly once: %+v", feed.Messages)
	}
	note := feed.Messages[0]
	if note.Check != bag.ID || !strings.Contains(note.Text, bag.Goal) || !strings.Contains(note.Text, "停掉") {
		t.Fatalf("the note does not say which task was stopped: %q", note.Text)
	}
	if note.Notify {
		t.Fatal("the note was raised as an alert")
	}
	var outcome, pushState string
	var seen bool
	if err := f.db.QueryRow(`SELECT outcome, seen, push_state FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, note.ID).Scan(&outcome, &seen, &pushState); err != nil {
		t.Fatal(err)
	}
	if outcome != "chat" || seen || pushState != "" {
		t.Fatalf("the note is not a plain unread note: outcome=%s seen=%v push=%q", outcome, seen, pushState)
	}
	if stored, err := s.readCheck(ctx, f.owner, bag.ID); err != nil || stored.Resolved == nil || stored.Enabled {
		t.Fatalf("the errand was not retired: %v %+v", err, stored)
	}
}

// The same holds for the task the wake-up was claimed for: a goal the agent
// rewrote is announced together with the decision that rewrote it.
func TestWakeUpThatRewritesItsOwnTaskSaysSoInTheConversation(t *testing.T) {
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

	const rewritten = "只在需要动身去码头时提醒我"
	ts, _ := newScriptedCheckWorker(t,
		manageEvent(t, s, f.owner, r.ID, "call-1", `"action":"update_goal","goal":"`+rewritten+`","reason":"计划变了"`),
		completeEvent(`{"outcome":"quiet"}`),
	)
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

	f.clock = *v.Next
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
		t.Fatalf("the rewrite was not announced exactly once: %+v", feed.Messages)
	}
	if note := feed.Messages[0].Text; !strings.Contains(note, r.Goal) || !strings.Contains(note, rewritten) {
		t.Fatalf("the note does not show what changed: %q", note)
	}
	stored, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil || stored.Goal != rewritten || !stored.Enabled || stored.Next == nil {
		t.Fatalf("the rewritten task is not the stored one: %v %+v", err, stored)
	}
}

// In a chat turn the model answers the traveler directly, so the store path
// does not add a second voice.
func TestChatRetirementDoesNotWriteASecondMessage(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Goal = "提醒我取寄存行李"
	r.Mode = "daily"
	r.Clock = "18:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	env := &toolEnv{s: s, ident: Identity{ID: f.owner}, forModel: true, check: &checkRunContext{conversation: r.Conversation}}
	out, err := chatManageCheckTool.run(ctx, env, json.RawMessage(`{"id":"`+r.ID+`","action":"resolve","revision":`+strconv.FormatInt(v.Revision, 10)+`,"reason":"已经拿了"}`))
	if err != nil || out.Status != "ok" {
		t.Fatalf("chat retirement failed: %v %+v", err, out)
	}
	var count int
	if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_messages WHERE owner_id=$1 AND conversation_id=$2`, f.owner, r.Conversation).Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 0 {
		t.Fatalf("chat wrote %d extra messages on top of its own reply", count)
	}
}

func TestCheckChangeNoteSpeaksTheTravelersLanguage(t *testing.T) {
	active := checkState{}
	active.Goal = "提醒我取行李"
	active.Locale = "zh-Hans"
	at := time.Now()
	retired := active
	retired.Resolved = &at
	rewritten := active
	rewritten.Goal = "只在需要动身时提醒"

	for _, locale := range []string{"zh-Hans", "en", ""} {
		if note := checkChangeNote(locale, active, active); note != "" {
			t.Fatalf("nothing changed but a note was written (%s): %q", locale, note)
		}
	}
	if note := checkChangeNote("zh-Hans", active, retired); !strings.Contains(note, "停掉") || !strings.Contains(note, active.Goal) {
		t.Fatalf("a retirement is not announced in Chinese: %q", note)
	}
	if note := checkChangeNote("en", active, retired); !strings.Contains(note, "stopped") || !strings.Contains(note, active.Goal) {
		t.Fatalf("a retirement is not announced in English: %q", note)
	}
	if note := checkChangeNote("zh-Hans", active, rewritten); !strings.Contains(note, "改成了") || !strings.Contains(note, active.Goal) || !strings.Contains(note, rewritten.Goal) {
		t.Fatalf("a rewrite does not show both goals: %q", note)
	}
	if note := checkChangeNote("zh-Hans", retired, active); !strings.Contains(note, "重新开启") {
		t.Fatalf("a reopen is not announced: %q", note)
	}
}
