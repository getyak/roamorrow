package harness

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// A turn may see when another conversation's task runs, never what it is
// about: those words must never reach this turn's prompt.
func TestListSchedulesKeepsAnotherConversationsWordsOut(t *testing.T) {
	f, mine := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()

	mine.Goal = "在京都赶船：去码头之前提醒我动身"
	mine.Mode = "daily"
	mine.Clock = "17:00"
	mine.At = nil
	mine.Reminder = false
	var saved checkState
	f.check("PUT", "", mine, 200, &saved)

	other := mine
	other.ID = checkSiblingID
	other.Conversation = "11111111-1111-4111-8111-111111111112"
	other.Goal = "在大阪取寄存行李并带回酒店"
	other.Clock = "09:00"
	var savedOther checkState
	f.check("PUT", "", other, 200, &savedOther)

	call := func(conversation string) []map[string]any {
		t.Helper()
		out, err := checkListTool.run(ctx, &toolEnv{s: s, ident: Identity{ID: f.owner}, forModel: true, conversation: conversation}, json.RawMessage(`{}`))
		if err != nil || out.Status != "ok" {
			t.Fatalf("list_schedules: %v %+v", err, out)
		}
		raw, err := json.Marshal(out.Data)
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(string(raw), other.Goal) || strings.Contains(string(raw), other.ID) {
			t.Fatalf("another conversation's own words or id reached this turn: %s", raw)
		}
		var payload struct {
			Schedules []map[string]any `json:"schedules"`
		}
		if err := json.Unmarshal(raw, &payload); err != nil {
			t.Fatal(err)
		}
		return payload.Schedules
	}

	// This conversation's own task stays whole, so the wake-up can still
	// manage it with the revision it just read.
	own := call(mine.Conversation)
	seen, redacted := 0, 0
	for _, v := range own {
		if v["goal"] == mine.Goal {
			seen++
			if v["id"] != mine.ID || v["revision"] == nil {
				t.Fatalf("this conversation's task lost what manage_check needs: %+v", v)
			}
		}
		if v["otherConversation"] == true {
			redacted++
			if v["clock"] != "09:00" || v["mode"] != "daily" || v["enabled"] != true {
				t.Fatalf("the timing needed to avoid an overlap is missing: %+v", v)
			}
			for _, hidden := range []string{"id", "revision", "goal", "last", "resolved", "resolution", "mutedUntil"} {
				if _, ok := v[hidden]; ok {
					t.Fatalf("%s of another conversation's task is still readable: %+v", hidden, v)
				}
			}
		}
	}
	if seen != 1 || redacted != 1 {
		t.Fatalf("expected one own and one redacted task, got %d and %d: %+v", seen, redacted, own)
	}

	// A turn that belongs to no conversation reads nobody's words.
	for _, v := range call("") {
		if _, ok := v["goal"]; ok && v["mode"] != "follow-up" {
			t.Fatalf("a task's goal was readable without a conversation: %+v", v)
		}
	}
}

// The same boundary holds on the scheduled path: a wake-up reads its own
// conversation's tasks whole and is sent only the timing of the others.
func TestScheduledWakeUpReadsOnlyItsOwnConversationsTasks(t *testing.T) {
	f, mine := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()

	mine.Goal = "在京都赶船：去码头之前提醒我动身"
	mine.Mode = "daily"
	mine.Clock = "17:00"
	mine.At = nil
	mine.Reminder = false
	var mineState checkState
	f.check("PUT", "", mine, 200, &mineState)

	other := mine
	other.ID = checkSiblingID
	other.Conversation = "11111111-1111-4111-8111-111111111112"
	other.Goal = "在大阪取寄存行李并带回酒店"
	other.Clock = "09:00"
	var otherState checkState
	f.check("PUT", "", other, 200, &otherState)

	// The worker streams every event of one wake-up and a tool answer goes
	// back as a receipt, so both are inspected.
	events := []string{
		toolEvent("call-read", "list_schedules", `{}`),
		completeEvent(`{"outcome":"quiet"}`),
	}
	runs := make(chan string, 4)
	receipts := make(chan string, 4)
	ts := httptest.NewServer(http.HandlerFunc(func(res http.ResponseWriter, req *http.Request) {
		body, _ := io.ReadAll(req.Body)
		switch req.URL.Path {
		case "/v1/companion/run":
			select {
			case runs <- string(body):
			default:
			}
			flusher, _ := res.(http.Flusher)
			for _, event := range events {
				io.WriteString(res, event+"\n")
				if flusher != nil {
					flusher.Flush()
				}
			}
		case "/v1/companion/receipt":
			select {
			case receipts <- string(body):
			default:
			}
			res.WriteHeader(http.StatusOK)
		default:
			res.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(ts.Close)
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

	f.clock = *mineState.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != mine.ID {
		t.Fatalf("claim %v %s", err, c.Item.ID)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}

	next := func(from chan string, what string) string {
		t.Helper()
		select {
		case raw := <-from:
			return raw
		case <-time.After(10 * time.Second):
			t.Fatalf("the wake-up never sent %s", what)
			return ""
		}
	}
	run, receipt := next(runs, "its request"), next(receipts, "the tool answer")
	for _, pair := range []struct{ what, raw string }{{"the request", run}, {"the tool answer", receipt}} {
		if strings.Contains(pair.raw, other.Goal) || strings.Contains(pair.raw, other.ID) {
			t.Fatalf("%s carried another conversation's own words: %s", pair.what, pair.raw)
		}
	}
	if !strings.Contains(receipt, mine.ID) || !strings.Contains(receipt, "otherConversation") {
		t.Fatalf("the tool answer did not show this task whole and the other one redacted: %s", receipt)
	}
}
