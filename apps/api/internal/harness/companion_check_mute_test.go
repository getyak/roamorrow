package harness

import (
	"strings"
	"testing"
	"time"
)

// "Not today" is a promise the system keeps: the note still reaches the
// conversation, the alert does not, and a fixed reminder is untouched.
func TestCompanionCheckMuteTodayKeepsTheNoteWithoutTheAlert(t *testing.T) {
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

	fixed := r
	fixed.ID = checkSiblingID
	fixed.Revision = 0
	fixed.Reminder = true
	fixed.Mode = "once"
	at := f.clock.Add(3 * time.Hour)
	fixed.At = &at
	f.check("PUT", "", fixed, 200, nil)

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

	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	for _, item := range feed.Items {
		switch item.ID {
		case r.ID:
			if item.MutedUntil == nil || !item.MutedUntil.After(f.clock) {
				t.Fatalf("the discretionary check was not muted: %+v", item)
			}
		case fixed.ID:
			if item.MutedUntil != nil {
				t.Fatalf("a fixed reminder must keep its alert: %+v", item)
			}
		}
	}

	// The next wake-up may still speak, but it must not raise an alert.
	quiet, _ := newScriptedCheckWorker(t, completeEvent(`{"outcome":"notify","message":"现在该出发了。"}`))
	s.cfg.DailyBriefWorkerURL = quiet.URL
	v = f.tick(*v.Next)
	if v.Last != "chat" {
		t.Fatalf("a muted check still alerted: %s", v.Last)
	}
	var pushState string
	if err := f.db.QueryRow(`SELECT push_state FROM harness.companion_check_results WHERE owner_id=$1 ORDER BY occurred_at DESC LIMIT 1`, f.owner).Scan(&pushState); err != nil {
		t.Fatal(err)
	}
	if pushState != "" {
		t.Fatalf("a push was queued while muted: %q", pushState)
	}
}

// The new reaction vocabulary is accepted and reaches the model.
func TestCompanionCheckFeedbackVocabulary(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	r.Mode = "interval"
	r.Minutes = 1
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)
	ts, worker := newScriptedCheckWorker(t, completeEvent(`{"outcome":"chat","message":"该出发了。"}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	v = f.tick(*v.Next)
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 1 {
		t.Fatalf("no message to react to: %+v", feed.Messages)
	}
	id := feed.Messages[0].ID
	f.check("PUT", "/feedback/"+id, map[string]string{"choice": "nonsense"}, 400, nil)
	for _, choice := range []string{"late", "less"} {
		f.check("PUT", "/feedback/"+id, map[string]string{"choice": choice, "note": "测试"}, 204, nil)
	}
	<-worker.runBody
	f.tick(*v.Next)
	run := <-worker.runBody
	for _, want := range []string{"late", "less"} {
		if !strings.Contains(run, want) {
			t.Fatalf("the next wake-up did not see %q: %s", want, run)
		}
	}
	// "done" is accepted as well, but it retires the task, so that task has
	// no next wake-up left to reach: see
	// TestFeedbackDoneRetiresTheTaskItWasGivenOn.
	f.check("PUT", "/feedback/"+id, map[string]string{"choice": "done", "note": "测试"}, 204, nil)
}
