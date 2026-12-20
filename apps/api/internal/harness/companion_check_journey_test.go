package harness

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

const checkBagID = "9c4a1f7e-52b8-4d3a-8f61-2b7c0e5d9a34"

// One record of the whole promise: the agent picks the next check time
// itself, a restart does not lose the task, and new evidence changes the
// decision. Editing a time by hand would only prove the editor works.
func TestCompanionCheckJourneyWaitsRestartsAndChanges(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()

	cafeAt := f.clock.Add(time.Minute)
	cafe := r
	cafe.Goal = "我在咖啡馆专心写东西，除非有紧急情况别提醒我"
	cafe.At = &cafeAt
	var cafeState checkState
	f.check("PUT", "", cafe, 200, &cafeState)

	ferryAt := f.clock.Add(30 * time.Minute)
	ferry := r
	ferry.ID = checkSiblingID
	ferry.Goal = "晚上赶船，算好最迟出发时间"
	ferry.At = &ferryAt
	var ferryState checkState
	f.check("PUT", "", ferry, 200, &ferryState)

	bagAt := f.clock.Add(60 * time.Minute)
	bag := r
	bag.ID = checkBagID
	bag.Goal = "去酒店前台取寄存行李"
	bag.At = &bagAt
	var bagState checkState
	f.check("PUT", "", bag, 200, &bagState)

	wake := func(at time.Time, wantID string, events ...string) {
		t.Helper()
		ts, _ := newScriptedCheckWorker(t, events...)
		s.cfg.DailyBriefWorkerURL = ts.URL
		s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
		f.clock = at
		c, e := s.claimCheck(ctx)
		if e != nil || c.Item.ID != wantID {
			t.Fatalf("claim %v %s, want %s", e, c.Item.ID, wantID)
		}
		if e = s.runCheck(ctx, c); e != nil {
			t.Fatal(e)
		}
	}
	messages := func() []checkResult {
		t.Helper()
		var feed checkFeed
		f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
		return feed.Messages
	}

	// 1. Focus: nothing here is worth an interruption.
	wake(cafeAt, cafe.ID, completeEvent(`{"outcome":"quiet"}`))
	if got := messages(); len(got) != 0 {
		t.Fatalf("the cafe woke the traveler: %+v", got)
	}

	// 2. The agent waits for evidence and chooses the next check time itself.
	wake(ferryAt, ferry.ID, completeEvent(`{"outcome":"later","recheck":"2026-12-21T15:50:00+08:00"}`))
	wantNext, _ := time.Parse(time.RFC3339, "2026-12-21T15:50:00+08:00")
	waiting, e := s.readCheck(ctx, f.owner, ferry.ID)
	if e != nil || !waiting.Enabled || waiting.Next == nil || !waiting.Next.Equal(wantNext) {
		t.Fatalf("the agent did not choose the next check: %+v %v", waiting, e)
	}
	if got := messages(); len(got) != 0 {
		t.Fatalf("waiting produced a message: %+v", got)
	}

	// 3. A worker dies after claiming. The task survives the restart and the
	// dead worker's late decision is refused.
	f.clock = wantNext
	dead, e := s.claimCheck(ctx)
	if e != nil || dead.Item.ID != ferry.ID {
		t.Fatalf("claim %v %s", e, dead.Item.ID)
	}
	f.clock = f.clock.Add(4 * time.Minute)
	alive, e := s.claimCheck(ctx)
	if e != nil || alive.Item.ID != ferry.ID || alive.Lease == dead.Lease {
		t.Fatalf("no takeover after the lease lapsed: %v %s", e, alive.Item.ID)
	}
	if e = s.finishCheck(ctx, dead, checkDecision{Outcome: "notify", Message: "旧的决定"}); !errors.Is(e, dailybrief.ErrStale) {
		t.Fatalf("a dead worker's decision was accepted: %v", e)
	}

	// 4. New evidence: the traveler's own words change the decision.
	if err := s.companionRuns.appendMessage(ctx, f.owner, r.Conversation, checkMessageID(1), "user", "行李我已经拿了", nil, f.clock); err != nil {
		t.Fatal(err)
	}
	ts, worker := newScriptedCheckWorker(t,
		manageEvent(t, s, f.owner, bag.ID, "call-1", `"action":"resolve","reason":"旅行者说行李已经拿了"`),
		completeEvent(`{"outcome":"notify","message":"行李已取，路程变慢，最迟 16:40 出发去码头。","recheck":"2026-12-21T16:30:00+08:00"}`),
	)
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	if e = s.runCheck(ctx, alive); e != nil {
		t.Fatal(e)
	}
	body := <-worker.runBody
	if !strings.Contains(body, "行李我已经拿了") {
		t.Fatalf("the wake-up never saw the traveler's words: %s", body)
	}

	retired, e := s.readCheck(ctx, f.owner, bag.ID)
	if e != nil || retired.Enabled || retired.Next != nil || retired.Resolved == nil || !strings.Contains(retired.Resolution, "行李") {
		t.Fatalf("the finished errand is still scheduled: %+v %v", retired, e)
	}
	wantAfter, _ := time.Parse(time.RFC3339, "2026-12-21T16:30:00+08:00")
	ferryAfter, e := s.readCheck(ctx, f.owner, ferry.ID)
	if e != nil || !ferryAfter.Enabled || ferryAfter.Next == nil || !ferryAfter.Next.Equal(wantAfter) || ferryAfter.Goal != ferry.Goal {
		t.Fatalf("the ferry goal did not survive: %+v %v", ferryAfter, e)
	}
	got := messages()
	if len(got) != 2 || got[0].Text != "行李已取，路程变慢，最迟 16:40 出发去码头。" || got[0].Check != ferry.ID {
		t.Fatalf("expected the live worker's alert first: %+v", got)
	}
	if note := got[1]; note.Check != bag.ID || !strings.Contains(note.Text, "停掉") {
		t.Fatalf("the retirement was not announced: %+v", note)
	}

	// The whole record, in order: quiet, wait, then a decision changed by new
	// evidence. Nothing from the dead worker.
	rows, e := f.db.Query(`SELECT outcome FROM harness.companion_check_results WHERE owner_id=$1 ORDER BY occurred_at`, f.owner)
	if e != nil {
		t.Fatal(e)
	}
	defer rows.Close()
	var outcomes []string
	for rows.Next() {
		var outcome string
		if e = rows.Scan(&outcome); e != nil {
			t.Fatal(e)
		}
		outcomes = append(outcomes, outcome)
	}
	if strings.Join(outcomes, ",") != "quiet,later,notify,chat" {
		t.Fatalf("record %v", outcomes)
	}

	var trace []byte
	if e = f.db.QueryRow(`SELECT trace_enc FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, alive.Lease).Scan(&trace); e != nil || len(trace) == 0 {
		t.Fatalf("no tool trace stored: %v", e)
	}
	plain, err := s.crypto.Open(TokenAAD(f.owner, "check-trace/"+alive.Lease), trace)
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
	t.Logf("record: cafe quiet at %s, ferry waited until %s, restart takeover at %s, alert after the traveler's words with next check %s", cafeAt, wantNext, f.clock, wantAfter)
}
