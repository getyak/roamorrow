package harness

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

// Saying the same thing twice is the one failure a traveler notices
// immediately: the companion looks like it forgot that it already spoke.
// The model is told what it already said, and the server holds back a repeat
// the model still makes.
func TestWakeUpNeverSendsTheSameWordsTwice(t *testing.T) {
	const advice = "去码头现在要 25 分钟，最迟 16:55 出发。"

	newTask := func(t *testing.T) (*dailyBriefPostgresFixture, checkRule, checkState) {
		t.Helper()
		f, r := newCheckFixture(t)
		r.Goal = "晚上赶船，算好最迟出发时间"
		r.Mode = "once"
		r.Reminder = false
		var v checkState
		f.check("PUT", "", r, 200, &v)
		return f, r, v
	}
	wake := func(t *testing.T, f *dailyBriefPostgresFixture, at time.Time, decision string) {
		t.Helper()
		s := f.h.srv
		ts, _ := newScriptedCheckWorker(t, completeEvent(decision))
		s.cfg.DailyBriefWorkerURL = ts.URL
		s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
		f.clock = at
		c, err := s.claimCheck(context.Background())
		if err != nil {
			t.Fatalf("claim at %s: %v", at, err)
		}
		if err = s.runCheck(context.Background(), c); err != nil {
			t.Fatalf("wake at %s: %v", at, err)
		}
	}
	delivered := func(t *testing.T, f *dailyBriefPostgresFixture) int {
		t.Helper()
		var n int
		if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_results WHERE owner_id=$1 AND outcome IN ('chat','notify')`, f.owner).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	latest := func(t *testing.T, f *dailyBriefPostgresFixture) (string, string) {
		t.Helper()
		var id, outcome string
		if err := f.db.QueryRow(`SELECT id::text,outcome FROM harness.companion_check_results WHERE owner_id=$1 ORDER BY occurred_at DESC LIMIT 1`, f.owner).Scan(&id, &outcome); err != nil {
			t.Fatal(err)
		}
		return id, outcome
	}
	decision := func(outcome, message string, recheck time.Time) string {
		raw, err := json.Marshal(map[string]string{"outcome": outcome, "message": message, "recheck": recheck.Format(time.RFC3339), "reason": "the traveler needs this now"})
		if err != nil {
			t.Fatal(err)
		}
		return string(raw)
	}

	// A note the conversation already carries is not written a second time,
	// and spacing alone does not make it a new message.
	t.Run("note", func(t *testing.T) {
		f, _, v := newTask(t)
		first := *v.Next
		wake(t, f, first, decision("chat", advice, first.Add(30*time.Minute)))
		wake(t, f, first.Add(30*time.Minute), decision("chat", "  去码头现在要 25 分钟，\n最迟 16:55 出发。 ", first.Add(60*time.Minute)))
		if n := delivered(t, f); n != 1 {
			t.Fatalf("the same note was written %d times", n)
		}
		id, outcome := latest(t, f)
		if outcome != "quiet" {
			t.Fatalf("the repeat is not recorded as a silence: %s", outcome)
		}
		entries := checkTraceEntries(t, f, id)
		if !hasCheckTrace(entries, "model_decision", "chat", "the traveler needs this now") {
			t.Fatalf("the decision the model made was not kept: %+v", entries)
		}
		if !hasCheckTrace(entries, "decision", "quiet", "the same words were already delivered in this conversation 30 minutes ago and it is already a note in this conversation, so nothing was sent again") {
			t.Fatalf("the silence has no recorded reason: %+v", entries)
		}
		// The follow-up the model owned survives the silence.
		stored, err := f.h.srv.readCheck(context.Background(), f.owner, v.ID)
		if err != nil || stored.Next == nil || !stored.Next.Equal(first.Add(60*time.Minute)) || !stored.Enabled {
			t.Fatalf("the recheck the model asked for was lost: %v %+v", err, stored)
		}
	})

	// An alert whose words the traveler has already read is not raised again.
	t.Run("alert already read", func(t *testing.T) {
		f, _, v := newTask(t)
		first := *v.Next
		wake(t, f, first, decision("notify", advice, first.Add(30*time.Minute)))
		id, _ := latest(t, f)
		f.check("POST", "/seen/"+id, nil, 204, nil)
		wake(t, f, first.Add(30*time.Minute), decision("notify", advice, first.Add(60*time.Minute)))
		if n := delivered(t, f); n != 1 {
			t.Fatalf("the same alert was raised %d times", n)
		}
		second, outcome := latest(t, f)
		if outcome != "quiet" {
			t.Fatalf("the repeat is not recorded as a silence: %s", outcome)
		}
		if entries := checkTraceEntries(t, f, second); !hasCheckTrace(entries, "decision", "quiet", "the same words were already delivered in this conversation 30 minutes ago and the traveler has read it, so nothing was sent again") {
			t.Fatalf("the silence has no recorded reason: %+v", entries)
		}
		var pushState string
		if err := f.db.QueryRow(`SELECT push_state FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, second).Scan(&pushState); err != nil {
			t.Fatal(err)
		}
		if pushState != "" {
			t.Fatalf("a second alert was queued: %q", pushState)
		}
	})

	// An alert that never reached a device is a promise not yet kept: the
	// same words are allowed out again.
	t.Run("alert that never arrived", func(t *testing.T) {
		f, _, v := newTask(t)
		first := *v.Next
		wake(t, f, first, decision("notify", advice, first.Add(30*time.Minute)))
		var reason string
		if err := f.db.QueryRow(`SELECT push_reason FROM harness.companion_check_results WHERE owner_id=$1 ORDER BY occurred_at DESC LIMIT 1`, f.owner).Scan(&reason); err != nil {
			t.Fatal(err)
		}
		if reason != checkPushSenderDisabled {
			t.Fatalf("this fixture is expected to have no sender: %q", reason)
		}
		wake(t, f, first.Add(30*time.Minute), decision("notify", advice, first.Add(60*time.Minute)))
		if n := delivered(t, f); n != 2 {
			t.Fatalf("an alert that never reached a device was held back: %d delivered", n)
		}
	})

	// Words the traveler answered since are an answer to them, not a repeat.
	t.Run("traveler spoke since", func(t *testing.T) {
		f, r, v := newTask(t)
		first := *v.Next
		wake(t, f, first, decision("notify", advice, first.Add(30*time.Minute)))
		if err := f.h.srv.companionRuns.appendMessage(context.Background(), f.owner, r.Conversation, checkMessageID(1), "user", "再说一遍？", nil, first.Add(5*time.Minute)); err != nil {
			t.Fatal(err)
		}
		wake(t, f, first.Add(30*time.Minute), decision("notify", advice, first.Add(60*time.Minute)))
		if n := delivered(t, f); n != 2 {
			t.Fatalf("an answer to the traveler was held back: %d delivered", n)
		}
	})

	// A check that says the same thing hours later is saying it again on
	// purpose.
	t.Run("outside the window", func(t *testing.T) {
		f, _, v := newTask(t)
		first := *v.Next
		wake(t, f, first, decision("notify", advice, first.Add(7*time.Hour)))
		wake(t, f, first.Add(7*time.Hour), decision("notify", advice, first.Add(8*time.Hour)))
		if n := delivered(t, f); n != 2 {
			t.Fatalf("a reminder from another part of the day was held back: %d delivered", n)
		}
	})
}

// The model is told what this conversation's checks already said, so it can
// add something instead of repeating itself.
func TestWakeUpSeesWhatItAlreadySaid(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	at := f.clock.Add(time.Minute)
	r.At = &at
	r.Goal = "晚上赶船，算好最迟出发时间"
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	ts, w := newScriptedCheckWorker(t, completeEvent(`{"outcome":"notify","message":"最迟 16:55 出发。","recheck":"`+at.Add(30*time.Minute).Format(time.RFC3339)+`"}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	f.clock = at
	c, err := s.claimCheck(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if err = s.runCheck(context.Background(), c); err != nil {
		t.Fatal(err)
	}

	ts2, w2 := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet","reason":"nothing new"}`))
	s.cfg.DailyBriefWorkerURL = ts2.URL
	f.clock = at.Add(30 * time.Minute)
	c, err = s.claimCheck(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if err = s.runCheck(context.Background(), c); err != nil {
		t.Fatal(err)
	}

	facts := func(body string) map[string]any {
		t.Helper()
		var req struct {
			Messages []struct {
				Role    string `json:"role"`
				Content string `json:"content"`
			} `json:"messages"`
		}
		if err := json.Unmarshal([]byte(body), &req); err != nil || len(req.Messages) == 0 {
			t.Fatalf("unreadable run body: %v %s", err, body)
		}
		var out map[string]any
		if err := json.Unmarshal([]byte(req.Messages[0].Content), &out); err != nil {
			t.Fatalf("unreadable facts: %v %s", err, req.Messages[0].Content)
		}
		return out
	}
	said, ok := facts(<-w2.runBody)["alreadySaid"].([]any)
	if !ok || len(said) != 1 {
		t.Fatalf("the second wake-up cannot see what it already said: %+v", said)
	}
	entry, _ := said[0].(map[string]any)
	if entry["text"] != "最迟 16:55 出发。" || entry["reached"] != false || entry["outcome"] != "notify" {
		t.Fatalf("the earlier delivery is not described honestly: %+v", entry)
	}
	if _, ok := facts(<-w.runBody)["alreadySaid"]; ok {
		t.Fatal("the first wake-up was told about words nobody had said yet")
	}
}
