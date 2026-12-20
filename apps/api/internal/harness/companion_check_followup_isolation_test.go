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

// A wake-up can neither read nor change follow-up reminders, and those
// reminders belong to no conversation, so their titles must never reach it.
func TestWakeUpNeverReadsFollowUpTitles(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	t.Cleanup(func() {
		if _, err := f.db.Exec("DELETE FROM harness.companion_reminders WHERE owner_id=$1", f.owner); err != nil {
			t.Error(err)
		}
	})

	const title = "给大阪的妈妈回电话"
	other := "11111111-1111-4111-8111-111111111112"
	created := &toolEnv{s: s, ident: Identity{ID: f.owner}, forModel: true, conversation: other, check: &checkRunContext{conversation: other}}
	if out, err := toolManageFollowUp.run(ctx, created, json.RawMessage(`{"action":"create","title":"`+title+`","dueAt":"2026-12-21T20:00:00+08:00"}`)); err != nil || out.Status != "ok" {
		t.Fatalf("the follow-up was not stored: %v %+v", err, out)
	}

	// A chat turn stores, changes and cancels follow-ups, so it still sees
	// them whole.
	chat := &toolEnv{s: s, ident: Identity{ID: f.owner}, forModel: true, conversation: r.Conversation, check: &checkRunContext{conversation: r.Conversation}}
	out, err := checkListTool.run(ctx, chat, json.RawMessage(`{}`))
	if err != nil || out.Status != "ok" {
		t.Fatalf("list_schedules: %v %+v", err, out)
	}
	raw, _ := json.Marshal(out.Data)
	if !strings.Contains(string(raw), title) {
		t.Fatalf("chat lost its follow-ups: %s", raw)
	}

	// The wake-up gets their timing and nothing else.
	r.Goal = "晚上赶船，算好最迟出发时间"
	r.Mode = "daily"
	r.Clock = "17:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	events := []string{toolEvent("call-read", "list_schedules", `{}`), completeEvent(`{"outcome":"quiet"}`)}
	receipts := make(chan string, 4)
	ts := httptest.NewServer(http.HandlerFunc(func(res http.ResponseWriter, req *http.Request) {
		body, _ := io.ReadAll(req.Body)
		switch req.URL.Path {
		case "/v1/companion/run":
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

	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != r.ID {
		t.Fatalf("claim %v %s", err, c.Item.ID)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	select {
	case receipt := <-receipts:
		if strings.Contains(receipt, title) {
			t.Fatalf("another conversation's follow-up title reached the wake-up: %s", receipt)
		}
		if !strings.Contains(receipt, "accountLevel") {
			t.Fatalf("the follow-up timing is missing: %s", receipt)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the wake-up never answered the tool call")
	}
}
