package harness

import (
	"context"
	"strings"
	"testing"
	"time"
)

// A check that came due while nothing could run it must not fire a stale
// alert when the phone comes back, and a recheck that crosses midnight has
// to land on the next day rather than in the past.
func TestCompanionCheckOfflineCatchUpAndMidnightRecheck(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()

	// 1. Three hours past its time: the wake-up expires and says nothing.
	staleAt := f.clock.Add(time.Minute)
	stale := r
	stale.Goal = "去酒店前台取寄存行李"
	stale.At = &staleAt
	var staleState checkState
	f.check("PUT", "", stale, 200, &staleState)
	f.clock = staleAt.Add(3 * time.Hour)
	c, e := s.claimCheck(ctx)
	if e != nil || c.Item.ID != stale.ID {
		t.Fatalf("claim %v %s", e, c.Item.ID)
	}
	if e = s.runCheck(ctx, c); e != nil {
		t.Fatal(e)
	}
	gone, e := s.readCheck(ctx, f.owner, stale.ID)
	if e != nil || gone.Last != "expired" || gone.Enabled || gone.Next != nil {
		t.Fatalf("a stale check survived the late window: %+v %v", gone, e)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 0 {
		t.Fatalf("an expired check reached the traveler: %+v", feed.Messages)
	}

	// 2. Ninety minutes past its time is still inside the window: it runs.
	lateAt := f.clock.Add(time.Minute)
	late := r
	late.ID = checkSiblingID
	late.Goal = "晚上赶船，算好最迟出发时间"
	late.At = &lateAt
	var lateState checkState
	f.check("PUT", "", late, 200, &lateState)
	f.clock = lateAt.Add(90 * time.Minute)
	ts, worker := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet"}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	c, e = s.claimCheck(ctx)
	if e != nil || c.Item.ID != late.ID {
		t.Fatalf("claim %v %s", e, c.Item.ID)
	}
	if e = s.runCheck(ctx, c); e != nil {
		t.Fatal(e)
	}
	<-worker.runBody
	ran, e := s.readCheck(ctx, f.owner, late.ID)
	if e != nil || ran.Last != "quiet" {
		t.Fatalf("a check inside the window did not run: %+v %v", ran, e)
	}

	// 3. 23:51 in Shanghai, and the agent wants to look again after midnight.
	f.clock = time.Date(2026, 12, 21, 15, 51, 0, 0, time.UTC)
	nightAt := f.clock.Add(time.Minute)
	night := r
	night.ID = checkBagID
	night.Goal = "到码头前再看一次路况"
	night.At = &nightAt
	var nightState checkState
	f.check("PUT", "", night, 200, &nightState)
	f.clock = nightAt
	c, e = s.claimCheck(ctx)
	if e != nil || c.Item.ID != night.ID {
		t.Fatalf("claim %v %s", e, c.Item.ID)
	}
	recheck := "2026-12-22T00:20:00+08:00"
	if e = s.finishCheck(ctx, c, checkDecision{Outcome: "later", Recheck: recheck}); e != nil {
		t.Fatal(e)
	}
	want, _ := time.Parse(time.RFC3339, recheck)
	got, e := s.readCheck(ctx, f.owner, night.ID)
	if e != nil || got.Next == nil || !got.Next.Equal(want) || !got.Enabled {
		t.Fatalf("the recheck did not cross midnight: %+v %v", got, e)
	}
	loc, _ := time.LoadLocation("Asia/Shanghai")
	if local := got.Next.In(loc); local.Day() != 22 || local.Hour() != 0 || local.Minute() != 20 {
		t.Fatalf("the next check is not 00:20 on the next local day: %v", local)
	}
}

// The device and the check can disagree about the local clock. The model is
// told both instead of being left to assume one of them.
func TestCompanionCheckTellsTheModelBothClocks(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Mode = "journey"
	r.At = nil
	r.Regions = true
	r.Zone = "Asia/Shanghai"
	var v checkState
	f.check("PUT", "", r, 200, &v)
	f.check("POST", "/observe/"+r.ID, map[string]any{
		"stage": "walking", "start": f.clock.Add(-time.Hour), "observed": f.clock,
		"revision": v.Revision, "region": checkRegion{"东京", "JP", "Asia/Tokyo"}, "source": "activity",
	}, 204, nil)
	ts, worker := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet"}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	c, e := s.claimCheck(ctx)
	if e != nil || c.Item.ID != r.ID {
		t.Fatalf("claim %v %s", e, c.Item.ID)
	}
	if e = s.runCheck(ctx, c); e != nil {
		t.Fatal(e)
	}
	body := <-worker.runBody
	for _, want := range []string{"deviceLocalNow", "Asia/Shanghai", "Asia/Tokyo"} {
		if !strings.Contains(body, want) {
			t.Fatalf("the wake-up never saw %q: %s", want, body)
		}
	}
}
