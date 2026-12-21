package harness

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// scriptedCheckWorker replays one wake-up: it streams the events a model would
// emit and answers the receipt the host posts after each tool call.
type scriptedCheckWorker struct {
	events  []string
	runBody chan string
}

func newScriptedCheckWorker(t *testing.T, events ...string) (*httptest.Server, *scriptedCheckWorker) {
	t.Helper()
	w := &scriptedCheckWorker{events: events, runBody: make(chan string, 4)}
	ts := httptest.NewServer(http.HandlerFunc(func(res http.ResponseWriter, req *http.Request) {
		switch req.URL.Path {
		case "/v1/companion/run":
			body, _ := io.ReadAll(req.Body)
			select {
			case w.runBody <- string(body):
			default:
			}
			flusher, _ := res.(http.Flusher)
			for _, event := range w.events {
				io.WriteString(res, event+"\n")
				if flusher != nil {
					flusher.Flush()
				}
			}
		case "/v1/companion/receipt":
			res.WriteHeader(http.StatusOK)
		default:
			res.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(ts.Close)
	return ts, w
}

// manageEvent builds a manage_check call against the revision a model would
// have just read from list_schedules.
func manageEvent(t *testing.T, s *Server, owner, id, callID, body string) string {
	t.Helper()
	item, err := s.readCheck(context.Background(), owner, id)
	if err != nil {
		t.Fatal(err)
	}
	return toolEvent(callID, "manage_check", fmt.Sprintf(`{"id":"%s","revision":%d,%s}`, id, item.Revision, body))
}

func toolEvent(id, name, args string) string {
	return `{"type":"tool","id":"` + id + `","name":"` + name + `","arguments":` + args + `}`
}

func completeEvent(text string) string {
	raw, _ := json.Marshal(map[string]string{"type": "complete", "text": text})
	return string(raw)
}

const checkSiblingID = "3f1c9a52-6c1d-4a2f-9a63-0f4b6f2f7c11"

func checkMessageID(i int) string {
	return fmt.Sprintf("00000000-0000-4000-8000-%012d", i)
}

// The traveler said in chat that the bag is already collected. The scheduled
// check must see those words, retire the errand that only existed for the bag,
// and keep the ferry goal alive.
func TestCompanionCheckRetiresFinishedErrandFromChat(t *testing.T) {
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

	// The traveler's own correction arrives through the conversation.
	if err := s.companionRuns.appendMessage(ctx, f.owner, bag.Conversation, checkMessageID(1), "user", "行李我已经拿了", nil, f.clock.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}

	ts, worker := newScriptedCheckWorker(t,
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

	run := <-worker.runBody
	if !strings.Contains(run, "行李我已经拿了") {
		t.Fatalf("the wake-up never saw the traveler's words: %s", run)
	}

	var feed checkFeed
	f.check("GET", "?conversation="+bag.Conversation, nil, 200, &feed)
	byID := map[string]checkState{}
	for _, item := range feed.Items {
		byID[item.ID] = item
	}
	retired, alive := byID[bag.ID], byID[ferry.ID]
	if retired.Enabled || retired.Next != nil || retired.Resolved == nil {
		t.Fatalf("the finished errand is still scheduled: %+v", retired)
	}
	if !strings.Contains(retired.Resolution, "行李") {
		t.Fatalf("no auditable reason: %q", retired.Resolution)
	}
	if !alive.Enabled || alive.Next == nil || alive.Goal != ferry.Goal {
		t.Fatalf("the ferry goal did not survive: %+v", alive)
	}

	// One wake-up must be answerable afterwards.
	var trace []byte
	if err = f.db.QueryRow(`SELECT trace_enc FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, c.Lease).Scan(&trace); err != nil {
		t.Fatal(err)
	}
	if len(trace) == 0 {
		t.Fatal("no tool trace stored")
	}
	plain, err := s.crypto.Open(TokenAAD(f.owner, "check-trace/"+c.Lease), trace)
	if err != nil {
		t.Fatal(err)
	}
	var entries []checkTraceEntry
	if err = json.Unmarshal(plain, &entries); err != nil {
		t.Fatal(err)
	}
	found := false
	for _, entry := range entries {
		if entry.Name == "manage_check" && entry.Status == "ok" {
			found = true
		}
	}
	if !found {
		t.Fatalf("trace does not show the retirement: %+v", entries)
	}
}

// A fixed reminder is the traveler's own promise. The model may report on it,
// never cancel it.
func TestCompanionCheckRefusesToRetireFixedReminder(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	at := f.clock.Add(3 * time.Hour)
	r.Goal = "18:30 提醒我给妈妈打电话"
	r.Mode = "once"
	r.At = &at
	r.Reminder = true
	var reminderState checkState
	f.check("PUT", "", r, 200, &reminderState)

	other := r
	other.ID = checkSiblingID
	other.Revision = 0
	other.Reminder = false
	other.At = nil
	other.Mode = "daily"
	other.Clock = "17:00"
	other.Goal = "晚上赶船"
	var otherState checkState
	f.check("PUT", "", other, 200, &otherState)

	ts, _ := newScriptedCheckWorker(t,
		manageEvent(t, s, f.owner, r.ID, "call-1", `"action":"resolve","reason":"已经打过了"`),
		completeEvent(`{"outcome":"quiet"}`),
	)
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

	f.clock = *otherState.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != other.ID {
		t.Fatalf("claim %v %s", err, c.Item.ID)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	for _, item := range feed.Items {
		if item.ID == r.ID {
			if !item.Enabled || item.Next == nil || item.Resolved != nil || !item.Reminder {
				t.Fatalf("a fixed reminder was retired by the model: %+v", item)
			}
			return
		}
	}
	t.Fatal("reminder disappeared")
}

// The running check may rewrite its own goal. The edit is committed with the
// decision, behind one revision fence.
func TestCompanionCheckRewritesItsOwnGoal(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Goal = "提醒我取行李并赶船"
	r.Mode = "daily"
	r.Clock = "17:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	ts, _ := newScriptedCheckWorker(t,
		manageEvent(t, s, f.owner, r.ID, "call-1", `"action":"update_goal","goal":"行李已取，只在需要动身去码头时提醒","reason":"旅行者说行李已经拿了"`),
		completeEvent(`{"outcome":"chat","message":"行李不用管了，17:40 停止登船，16:50 之前要出门。"}`),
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
	item := feed.Items[0]
	if item.Goal != "行李已取，只在需要动身去码头时提醒" {
		t.Fatalf("goal not rewritten: %q", item.Goal)
	}
	if item.Revision != v.Revision+1 {
		t.Fatalf("the staged edit and the decision must share one revision: %d -> %d", v.Revision, item.Revision)
	}
	if !item.Enabled || item.Next == nil {
		t.Fatalf("a rewritten goal must stay scheduled: %+v", item)
	}
	if len(feed.Messages) != 2 || !strings.Contains(feed.Messages[0].Text, "16:50") {
		t.Fatalf("decision not delivered: %+v", feed.Messages)
	}
	if note := feed.Messages[1].Text; !strings.Contains(note, "改成了") || !strings.Contains(note, "行李已取，只在需要动身去码头时提醒") {
		t.Fatalf("the rewrite was not announced: %q", note)
	}
	// A change note must not consume the revision of tomorrow's run.
	f.clock = *item.Next
	next, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.finishCheck(ctx, next, checkDecision{Outcome: "quiet"}); err != nil {
		t.Fatalf("first run after the model rewrite: %v", err)
	}
}

// A retired check is reversible, and invalid edits never reach the store.
func TestCompanionCheckReopensRetiredErrand(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Mode = "daily"
	r.Clock = "18:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)
	resolved, err := s.applyCheckChange(ctx, f.owner, r.Conversation, checkGoalChange{ID: r.ID, Action: checkActionResolve, Reason: "已经拿了", Revision: &v.Revision}, false)
	if err != nil {
		t.Fatal(err)
	}
	reopened, err := s.applyCheckChange(ctx, f.owner, r.Conversation, checkGoalChange{ID: r.ID, Action: checkActionReopen, Reason: "其实还没拿", Revision: &resolved.Revision}, false)
	if err != nil {
		t.Fatal(err)
	}
	if !reopened.Enabled || reopened.Next == nil || reopened.Resolved != nil {
		t.Fatalf("reopen did not restore the schedule: %+v", reopened)
	}
	if validCheckChange(checkGoalChange{ID: r.ID, Action: "delete", Revision: &v.Revision}) {
		t.Fatal("accepted an unknown action")
	}
	if validCheckChange(checkGoalChange{ID: "not-a-uuid", Action: checkActionResolve, Revision: &v.Revision}) {
		t.Fatal("accepted an invalid id")
	}
	if validCheckChange(checkGoalChange{ID: r.ID, Action: checkActionResolve}) {
		t.Fatal("accepted a change without the revision it was read at")
	}
	if _, err = s.applyCheckChange(ctx, f.owner, r.Conversation, checkGoalChange{ID: r.ID, Action: checkActionResolve, Reason: "again", Revision: &reopened.Revision}, false); err != nil {
		t.Fatal(err)
	}
	if _, err = s.applyCheckChange(ctx, f.owner, r.Conversation, checkGoalChange{ID: "11111111-1111-4111-8111-111111111111", Action: checkActionResolve, Revision: &v.Revision}, false); err == nil {
		t.Fatal("resolved a check that does not exist")
	}
}

// The conversation window is what changed since the last wake-up, not the
// whole transcript.
func TestCompanionCheckConversationWindowIsBounded(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Mode = "daily"
	r.Clock = "09:00"
	r.At = nil
	var v checkState
	f.check("PUT", "", r, 200, &v)
	for i := range 20 {
		if err := s.companionRuns.appendMessage(ctx, f.owner, r.Conversation, checkMessageID(i), "user", "旧消息", nil, f.clock.Add(-time.Hour)); err != nil {
			t.Fatal(err)
		}
	}
	if err := s.companionRuns.appendMessage(ctx, f.owner, r.Conversation, checkMessageID(99), "user", "新消息", nil, f.clock); err != nil {
		t.Fatal(err)
	}
	recent, err := s.companionRuns.historySince(ctx, f.owner, r.Conversation, f.clock.Add(-time.Minute), 12, 400)
	if err != nil {
		t.Fatal(err)
	}
	if len(recent) != 1 || recent[0].Text != "新消息" {
		t.Fatalf("window is not bounded to what changed: %+v", recent)
	}
	all, err := s.companionRuns.historySince(ctx, f.owner, r.Conversation, f.clock.Add(-2*time.Hour), 12, 400)
	if err != nil {
		t.Fatal(err)
	}
	if len(all) != 12 {
		t.Fatalf("the count bound is not applied: %d", len(all))
	}
}
