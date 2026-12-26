package harness

import (
	"context"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

// The scenario from the goal, replayed with its own numbers: an 18:00 ferry
// that stops boarding at 17:40, ten minutes to collect the bag and ten
// minutes of slack. The way to the pier takes 25 minutes, then 40. The latest
// departure moves 16:55 -> 16:40, and to 16:50 once the bag is already
// collected. The worker is scripted, so this proves what the system keeps
// true — the tool is reachable, an outdated number is corrected rather than
// repeated, a finished errand is retired, and a wake-up that tries to recheck
// in the past writes nothing — not that the model does the arithmetic well.
func TestCompanionCheckRecomputesDepartureAndWithdrawsOutdatedAdvice(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	s.cfg.GoogleRoutesAPIKey = "fixture"
	s.cfg.GoogleRoutesAccount = f.owner
	zone := time.FixedZone("CST", 8*60*60)
	at := func(hour, minute int) time.Time { return time.Date(2026, 12, 21, hour, minute, 0, 0, zone) }

	// The provider first says 25 minutes, then 40.
	calls := 0
	s.socialClient.Transport = travelRoundTrip(func(*http.Request) (*http.Response, error) {
		calls++
		payload := `{"routes":[{"legs":[{"distanceMeters":2100,"duration":"1500s"}]}]}`
		if calls > 1 {
			payload = `{"routes":[{"legs":[{"distanceMeters":3300,"duration":"2400s"}]}]}`
		}
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(payload))}, nil
	})

	ferryAt := at(16, 0)
	ferry := r
	ferry.Goal = "晚上 18:00 的船，17:40 停止登船。从 Kyoto 的 Hotel 到 Pier 之前算好最迟出发时间；取包要 10 分钟，再留 10 分钟余量"
	ferry.Routes = true
	ferry.TravelTime = true
	ferry.At = &ferryAt
	var ferryState checkState
	f.check("PUT", "", ferry, 200, &ferryState)

	bagAt := at(16, 50)
	bag := r
	bag.ID = checkBagID
	bag.Goal = "去酒店前台取寄存行李"
	bag.At = &bagAt
	var bagState checkState
	f.check("PUT", "", bag, 200, &bagState)

	tool := toolEvent("call-1", "check_travel_time", `{"city":"Kyoto","country":"JP","stops":["Hotel","Pier"],"mode":"drive"}`)
	messages := func() []checkResult {
		t.Helper()
		var feed checkFeed
		f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
		return feed.Messages
	}
	wake := func(now time.Time, events ...string) {
		t.Helper()
		ts, _ := newScriptedCheckWorker(t, events...)
		s.cfg.DailyBriefWorkerURL = ts.URL
		s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
		f.clock = now
		c, err := s.claimCheck(ctx)
		if err != nil || c.Item.ID != ferry.ID {
			t.Fatalf("claim at %s: %v", now, err)
		}
		if err = s.runCheck(ctx, c); err != nil {
			t.Fatalf("wake at %s: %v", now, err)
		}
	}

	// 1. 25 minutes on the road: the latest departure is 16:55, and the
	//    companion chooses to look again before then.
	wake(at(16, 0), tool,
		completeEvent(`{"outcome":"notify","message":"去码头现在要 25 分钟，加上取包和余量，最迟 16:55 出发。","recheck":"2026-12-21T16:40:00+08:00"}`))
	got := messages()
	if len(got) != 1 || !strings.Contains(got[0].Text, "16:55") {
		t.Fatalf("the first advice is missing: %+v", got)
	}

	// 2. The road got slower. The earlier number is now wrong and is
	//    corrected, not repeated.
	wake(at(16, 40), tool,
		completeEvent(`{"outcome":"notify","message":"路变慢了，现在要 40 分钟：最迟出发提前到 16:40，之前说的 16:55 已经过时。","recheck":"2026-12-21T16:45:00+08:00"}`))
	got = messages()
	if len(got) != 2 || !strings.Contains(got[1].Text, "16:40") || !strings.Contains(got[1].Text, "过时") {
		t.Fatalf("the outdated advice was not corrected: %+v", got)
	}

	// 3. The traveler says the bag is already collected: the errand is
	//    retired, the ferry goal stays, and the slack is recomputed.
	if err := s.companionRuns.appendMessage(ctx, f.owner, r.Conversation, checkMessageID(1), "user", "行李我已经拿了", nil, at(16, 44)); err != nil {
		t.Fatal(err)
	}
	wake(at(16, 45),
		manageEvent(t, s, f.owner, bag.ID, "call-2", `"action":"resolve","reason":"旅行者说行李已经拿了"`),
		tool,
		completeEvent(`{"outcome":"notify","message":"行李已取，不用再留取包时间：最迟 16:50 出发去码头。","recheck":"2026-12-21T17:00:00+08:00"}`))
	got = messages()
	if len(got) != 4 || !strings.Contains(got[2].Text, "16:50") {
		t.Fatalf("the recomputed departure is missing: %+v", got)
	}
	// Retiring the errand is a change to the traveler's own plan, so it is
	// said in the conversation even though the advice already went out.
	if note := got[3]; note.Check != bag.ID || !strings.Contains(note.Text, "停掉") || note.Notify {
		t.Fatalf("the retirement was not announced as a plain note: %+v", note)
	}
	retired, err := s.readCheck(ctx, f.owner, bag.ID)
	if err != nil || retired.Enabled || retired.Resolved == nil {
		t.Fatalf("the finished errand is still scheduled: %+v %v", retired, err)
	}
	alive, err := s.readCheck(ctx, f.owner, ferry.ID)
	if err != nil || !alive.Enabled || alive.Next == nil || !alive.Next.Equal(at(17, 0)) || alive.Goal != ferry.Goal {
		t.Fatalf("the ferry goal did not survive: %+v %v", alive, err)
	}

	// The outdated number is only ever quoted to retract it: the advice
	// that follows never presents 16:55 as the latest departure again.
	if !strings.Contains(got[0].Text, "16:55") || !strings.Contains(got[1].Text, "过时") || strings.Contains(got[2].Text, "16:55") {
		t.Fatalf("an outdated number came back as advice: %+v", got)
	}

	// 4. After the latest departure has passed, a wake-up that tries to look
	//    again in the past writes nothing at all: no message, no new revision.
	before, err := s.readCheck(ctx, f.owner, ferry.ID)
	if err != nil {
		t.Fatal(err)
	}
	ts, _ := newScriptedCheckWorker(t, tool,
		completeEvent(`{"outcome":"later","recheck":"2026-12-21T16:40:00+08:00"}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	f.clock = at(17, 0)
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != ferry.ID {
		t.Fatalf("claim: %v", err)
	}
	if err = s.runCheck(ctx, c); err == nil {
		t.Fatal("a recheck in the past was accepted")
	}
	after, err := s.readCheck(ctx, f.owner, ferry.ID)
	if err != nil {
		t.Fatal(err)
	}
	if after.Revision != before.Revision || !after.Next.Equal(*before.Next) || len(messages()) != 4 {
		t.Fatalf("a refused wake-up still changed the task: %+v -> %+v", before, after)
	}
	if calls != 4 {
		t.Fatalf("provider calls %d", calls)
	}
	t.Logf("latest departure 16:55 -> 16:40 -> 16:50; %d provider lookups; a recheck in the past was refused", calls)
}
