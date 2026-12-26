package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
	"github.com/gin-gonic/gin"
)

const checkPath = "/v1/harness/companion-checks"

func newCheckFixture(t *testing.T) (*dailyBriefPostgresFixture, checkRule) {
	f := newDailyBriefPostgresFixture(t)
	s := f.h.srv
	s.cfg.CompanionRuntime = "dsh_openai"
	s.initCompanionRuns()
	f.clock = time.Date(2026, 12, 21, 7, 0, 0, 0, time.UTC)
	t.Cleanup(func() {
		for _, table := range []string{"companion_check_activities", "companion_check_devices", "companion_checks", "companion_messages", "companion_conversations"} {
			if _, e := f.db.Exec("DELETE FROM harness."+table+" WHERE owner_id=$1", f.owner); e != nil {
				t.Error(e)
			}
		}
	})
	at := f.clock.Add(time.Minute)
	return f, checkRule{ID: dailyBriefTestID, Conversation: "0201b739-c562-4114-9eb8-6c0075d8e676", Mode: "once", Zone: "Asia/Shanghai", Goal: "Check departure", Enabled: true, Notify: true, At: &at, Locale: "zh-Hans"}
}
func (f *dailyBriefPostgresFixture) check(method, suffix string, body any, want int, out any) {
	f.t.Helper()
	res := doJSON(f.t, f.h, method, checkPath+suffix, dailyBriefFixtureToken, body)
	if res.Code != want {
		f.t.Fatalf("%s %s: %d %s", method, suffix, res.Code, res.Body)
	}
	if out != nil {
		if err := json.Unmarshal(res.Body.Bytes(), out); err != nil {
			f.t.Fatal(err)
		}
	}
}
func (f *dailyBriefPostgresFixture) tick(at time.Time) checkState {
	f.t.Helper()
	f.clock = at
	s := f.h.srv
	ctx := context.Background()
	c, e := s.claimCheck(ctx)
	if e != nil || c.Owner != f.owner {
		f.t.Fatalf("claim: %v", e)
	}
	if e = s.runCheck(ctx, c); e != nil {
		f.t.Fatal(e)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+c.Item.Conversation, nil, 200, &feed)
	item := feed.Items[0]
	f.t.Logf("at=%s outcome=%s next=%v messages=%+v", at, item.Last, item.Next, feed.Messages)
	return item
}
func TestCompanionCheckRevisionAndDelivery(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Reminder = true
	var v checkState
	f.check("PUT", "", r, 200, &v)
	f.check("PUT", "", r, 409, nil)
	other := doJSON(t, f.h, "GET", checkPath+"?conversation="+r.Conversation, dailyBriefOtherToken, nil)
	if other.Code != 200 || other.Body.String() != `{"items":[],"messages":[]}` {
		t.Fatal("account isolation")
	}
	f.clock = *v.Next
	c, e := s.claimCheck(ctx)
	if e != nil {
		t.Fatal(e)
	}
	if _, e = s.claimCheck(ctx); !errors.Is(e, sql.ErrNoRows) {
		t.Fatal("double claim")
	}
	r = v.checkRule
	r.Enabled = false
	f.check("PUT", "", r, 200, &v)
	if e = s.runCheck(ctx, c); !errors.Is(e, dailybrief.ErrStale) {
		t.Fatal("late delivery", e)
	}
	r = v.checkRule
	r.Enabled = true
	at := f.clock.Add(time.Hour)
	r.At = &at
	f.check("PUT", "", r, 200, &v)
	v = f.tick(at)
	if v.Enabled || v.Next != nil {
		t.Fatal("once repeated")
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 1 || feed.Messages[0].Text != r.Goal || feed.Messages[0].Notify {
		t.Fatal(feed)
	}
	f.check("POST", "/seen/"+feed.Messages[0].ID, nil, 204, nil)
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 0 {
		t.Fatal("redelivery")
	}
	f.check("DELETE", "/"+r.ID, map[string]int64{"revision": r.Revision}, 409, nil)
	f.check("DELETE", "/"+r.ID, map[string]int64{"revision": v.Revision}, 204, nil)
}
func TestCompanionCheckObservationAndRecheck(t *testing.T) {
	f, r := newCheckFixture(t)
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		json.NewEncoder(w).Encode(map[string]string{"type": "complete", "text": `{"outcome":"later","recheck":"2026-12-21T15:10:00+08:00"}`})
	}))
	defer ts.Close()
	f.h.srv.cfg.DailyBriefWorkerURL = ts.URL
	f.h.srv.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	r.Mode = "journey"
	r.At = nil
	var v checkState
	f.check("PUT", "", r, 200, &v)
	start := f.clock.Add(-time.Hour)
	observe := func(rev int64, at time.Time, status int) {
		f.check("POST", "/observe/"+r.ID, map[string]any{"stage": "cafe", "start": start, "observed": at, "revision": rev}, status, nil)
	}
	observe(1, start, 400)
	observe(1, f.clock, 204)
	observe(1, f.clock, 409)
	v = f.tick(f.clock)
	if v.Last != "later" || v.Next == nil || v.Next.Sub(f.clock) != 10*time.Minute {
		t.Fatal(v)
	}
	observe(v.Revision, f.clock.Add(time.Second), 204)
	v = f.tick(*v.Next)
	if !v.Waiting || v.Next != nil {
		t.Fatal(v)
	}
	observe(v.Revision, f.clock, 204)
	if _, e := f.h.srv.claimCheck(context.Background()); e != nil {
		t.Fatal(e)
	}
}
func TestCompanionCheckLive(t *testing.T) {
	url := os.Getenv("ROAMORROW_LIVE_CHECK_URL")
	if url == "" {
		t.Skip("requires private DSH worker")
	}
	for _, tc := range []struct{ name, goal string }{
		{"edit", "今天 15:40 有预约，路上要走22分钟，希望提前8分钟到。只在需要动身时提醒我，早了就自己算好下次检查时间。"},
		{"focus", "我在咖啡馆专心写东西，今天已安排好，除非有紧急情况，别提醒我。"},
		{"walk", "刚走了两小时，离集合还有45分钟，回去走路需30分钟。现在想休息一会儿，帮我算算能休息多久，给我留5分钟余量。"},
		{"boat", "船还没靠岸，靠岸前别打扰我。"},
		{"flight", "航班已落地，下一班车16:00发车。步行到站要25分钟，留10分钟找站台。现在有必要出发吗？到该动身的时候提醒我。"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f, r := newCheckFixture(t)
			s := f.h.srv
			s.cfg.DailyBriefWorkerURL = url
			s.cfg.DailyBriefWorkerToken = os.Getenv("ROAMORROW_LIVE_CHECK_TOKEN")
			r.Goal = tc.goal
			var v checkState
			if tc.name == "edit" {
				at := f.clock.Add(20 * time.Minute)
				r.At = &at
				f.check("PUT", "", r, 200, &v)
				f.check("POST", "/preview", map[string]any{"text": "把这次检查改到今天15:01，保留原目标，让旅伴判断何时提醒。", "rule": v.checkRule}, 200, &r)
				t.Logf("preview %s %v", r.Goal, r.At)
				if r.At == nil || r.At.Sub(f.clock) != time.Minute || r.Reminder || r.Revision != 1 {
					t.Fatal(r)
				}
			}
			if tc.name == "focus" || tc.name == "boat" {
				r.Mode = "journey"
				r.At = nil
			}
			f.check("PUT", "", r, 200, &v)
			at := f.clock.Add(time.Minute)
			if r.Mode == "journey" {
				stage := "cafe"
				if tc.name == "boat" {
					stage = "boat"
				}
				f.check("POST", "/observe/"+r.ID, map[string]any{"stage": stage, "start": f.clock.Add(-125 * time.Minute), "observed": f.clock, "revision": v.Revision}, 204, nil)
				at = f.clock
			}
			v = f.tick(at)
			if tc.name == "walk" {
				if v.Next == nil || v.Next.UTC().Minute() != 10 || v.Next.UTC().Hour() != 7 {
					t.Fatal("did not schedule return")
				}
				v = f.tick(*v.Next)
				if v.Last != "notify" && v.Last != "chat" {
					t.Fatal("missed return")
				}
			} else if tc.name == "edit" || tc.name == "flight" {
				mins := 10
				if tc.name == "flight" {
					mins = 25
				}
				if v.Next == nil || v.Next.Minute() != mins || v.Next.UTC().Hour() != 7 {
					t.Fatal("departure check missed")
				}
				v = f.tick(*v.Next)
				if v.Last != "notify" && v.Last != "chat" {
					t.Fatal("missed departure")
				}
			} else if r.Mode == "journey" && v.Last != "quiet" && v.Last != "later" {
				t.Fatal("unwanted interruption")
			}
		})
	}
}

func TestCompanionCheckRecurrenceAndClockChanges(t *testing.T) {
	r := checkRule{ID: dailyBriefTestID, Conversation: dailyBriefTestID, Goal: "daily", Mode: "daily", Enabled: true}
	for _, tc := range []struct{ zone, clock, now, expected string }{
		{"Asia/Shanghai", "09:00", "2026-12-21T00:59:59Z", "2026-12-21T01:00:00Z"},
		{"Asia/Shanghai", "21:00", "2026-12-21T13:00:00Z", "2026-12-22T13:00:00Z"},
		{"America/New_York", "02:30", "2026-03-08T05:00:00Z", "2026-03-08T07:00:00Z"},
		{"America/New_York", "01:30", "2026-11-01T05:30:00Z", "2026-11-02T06:30:00Z"},
	} {
		r.Zone, r.Clock = tc.zone, tc.clock
		now, _ := time.Parse(time.RFC3339, tc.now)
		next, err := r.first(now)
		if err != nil || next.UTC().Format(time.RFC3339) != tc.expected {
			t.Errorf("next %v err %v", next, err)
		}
	}
	r.Zone = "Local"
	if _, err := r.first(time.Now()); err == nil {
		t.Fatal("server time zone leaked")
	}
}
func TestCompanionCheckRecheckPreservesDailyAnchor(t *testing.T) {
	f, r := newCheckFixture(t)
	r.Mode = "daily"
	r.Clock = "15:01"
	r.At = nil
	r.Notify = false
	var v checkState
	f.check("PUT", "", r, 200, &v)
	f.clock = *v.Next
	ctx := context.Background()
	s := f.h.srv
	c, e := s.claimCheck(ctx)
	if e != nil {
		t.Fatal(e)
	}
	if e = s.finishCheck(ctx, c, checkDecision{Outcome: "later", Recheck: f.clock.Add(-time.Minute).Format(time.RFC3339)}); e == nil {
		t.Fatal("accepted past time")
	}
	if e = s.finishCheck(ctx, c, checkDecision{Outcome: "later", Recheck: f.clock.Add(5 * time.Minute).Format(time.RFC3339)}); e != nil {
		t.Fatal(e)
	}
	f.clock = f.clock.Add(5 * time.Minute)
	c, e = s.claimCheck(ctx)
	if e != nil {
		t.Fatal(e)
	}
	if e = s.finishCheck(ctx, c, checkDecision{Outcome: "notify", Message: "Take a break"}); e != nil {
		t.Fatal(e)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 1 || feed.Messages[0].Notify || !feed.Items[0].Next.Equal(v.Next.Add(24*time.Hour)) {
		t.Fatal(feed)
	}
}
func TestCompanionCheckConsentAndRevocation(t *testing.T) {
	f, r := newCheckFixture(t)
	r.Mode = "journey"
	r.At = nil
	var v checkState
	f.check("PUT", "", r, 200, &v)
	x := map[string]any{"stage": "stop", "start": f.clock.Add(-time.Hour), "observed": f.clock, "revision": v.Revision, "suggestions": []string{"Garden"}}
	f.check("POST", "/observe/"+r.ID, x, 400, nil)
	delete(x, "suggestions")
	x["latitude"] = 1.5
	f.check("POST", "/observe/"+r.ID, x, 400, nil)
	delete(x, "latitude")
	f.check("POST", "/observe/"+r.ID, x, 204, nil)
	ctx := context.Background()
	s := f.h.srv
	c, e := s.claimCheck(ctx)
	if e != nil {
		t.Fatal(e)
	}
	if !c.Item.Observation.Start.Equal(f.clock) {
		t.Fatal("evidence predates grant")
	}
	f.check("DELETE", "/"+r.ID, map[string]int64{"revision": c.Item.Revision}, 204, nil)
	if e = s.finishCheck(ctx, c, checkDecision{Outcome: "chat", Message: "Old"}); !errors.Is(e, dailybrief.ErrStale) {
		t.Fatal(e)
	}
}
func TestCompanionCheckLiveChatSelection(t *testing.T) {
	if os.Getenv("ROAMORROW_LIVE_CHECK_URL") == "" {
		t.Skip("requires private DSH worker")
	}
	f, r := newCheckFixture(t)
	s := f.h.srv
	s.cfg.DailyBriefWorkerURL = os.Getenv("ROAMORROW_LIVE_CHECK_URL")
	s.cfg.DailyBriefWorkerToken = os.Getenv("ROAMORROW_LIVE_CHECK_TOKEN")
	r.Mode = "daily"
	r.Clock = "09:00"
	r.At = nil
	r.Goal = "出发前判断是否需要提醒我带上相机"
	f.check("PUT", "", r, 200, nil)
	state := companionCheckpoint{Context: companionTurnContext{CatalogVersion: 2, TimeZone: r.Zone, Locale: r.Locale, DeviceTools: []string{briefView, calendarView, checkView, "manage_follow_up"}}}
	save := func(companionCheckpoint) error { return nil }
	result, err := s.runCompanionTurn(context.Background(), Identity{ID: f.owner}, &state, nil, "把每天早上判断要不要带相机的那项安排改成八点半，其他不动。", save, save)
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("Chat: %s", result.Reply)
	read, matched := false, false
	for _, c := range result.Trace {
		t.Logf("%s %s", c.Name, c.Status)
		if c.Name == "list_schedules" && c.Status == "ok" {
			read = true
		}
		if read && c.Name == checkView && c.Status == "scheduled" && strings.Contains(string(c.Presentation), r.ID) {
			matched = true
		}
	}
	if !matched {
		t.Fatal("did not discover and target the actual task")
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Items) != 1 || feed.Items[0].Clock != "09:00" {
		t.Fatal("changed a schedule without confirmation")
	}
}
func TestCompanionCheckLiveCafe(t *testing.T) {
	if os.Getenv("ROAMORROW_LIVE_CHECK_URL") == "" {
		t.Skip("requires private DSH worker")
	}
	f, r := newCheckFixture(t)
	s := f.h.srv
	s.cfg.DailyBriefWorkerURL = os.Getenv("ROAMORROW_LIVE_CHECK_URL")
	s.cfg.DailyBriefWorkerToken = os.Getenv("ROAMORROW_LIVE_CHECK_TOKEN")
	r.Mode = "journey"
	r.At = nil
	r.Nearby = true
	r.Goal = "我想喝完咖啡去附近散步。停留不到两小时先别打扰，满两小时再根据附近可选的地方给我一个具体建议，喜欢水边。"
	var v checkState
	f.check("PUT", "", r, 200, &v)
	start := f.clock
	observe := func() {
		f.check("POST", "/observe/"+r.ID, map[string]any{"stage": "cafe", "start": start, "observed": f.clock, "revision": v.Revision, "suggestions": []string{"河畔步道", "旧城书店"}}, 204, nil)
	}
	observe()
	v = f.tick(f.clock)
	if v.Last != "later" || v.Next == nil || v.Next.Sub(start) != 2*time.Hour {
		t.Fatal("missing dwell recheck")
	}
	v = f.tick(*v.Next)
	if !v.Waiting {
		t.Fatal("stale observation")
	}
	observe()
	v = f.tick(f.clock)
	if !strings.Contains(v.Previous, "河畔步道") {
		t.Fatal("missed a supported option")
	}
}

// Run only against a disposable evaluation database. This exercises the actual
// queue and clock, rather than directly calling the handler at a simulated date.
func TestCompanionCheckLiveWallClock(t *testing.T) {
	if os.Getenv("ROAMORROW_LIVE_CHECK_WALL") != "1" || os.Getenv("ROAMORROW_LIVE_CHECK_URL") == "" {
		t.Skip("requires disposable worker and database")
	}
	f, r := newCheckFixture(t)
	s := f.h.srv
	s.cfg.DailyBriefWorkerURL = os.Getenv("ROAMORROW_LIVE_CHECK_URL")
	s.cfg.DailyBriefWorkerToken = os.Getenv("ROAMORROW_LIVE_CHECK_TOKEN")
	s.now = time.Now
	location, _ := time.LoadLocation(r.Zone)
	now := time.Now().In(location).Truncate(time.Second)
	due := now.Add(45 * time.Second)
	first := now.Add(2 * time.Second)
	later := now.Add(30 * time.Minute)
	r.At = &later
	r.Goal = "请在" + due.Format(time.RFC3339) + "提醒我出门去车站，记得带充电线。没到这个时间就保持安静，到点再来检查。"
	var v checkState
	f.check("PUT", "", r, 200, &v)
	r = v.checkRule
	r.At = &first
	f.check("PUT", "", r, 200, &v)
	t.Logf("created %s moved from %s to %s; target %s", now, later, first, due)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { defer close(done); s.RunCompanionChecks(ctx) }()
	defer func() { cancel(); <-done }()
	var rescheduled bool
	for time.Now().Before(due.Add(90 * time.Second)) {
		var feed checkFeed
		f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
		v = feed.Items[0]
		if v.Last == "later" && !rescheduled {
			t.Logf("recheck at %v, no message: %t", v.Next, len(feed.Messages) == 0)
			rescheduled = v.Next != nil && v.Next.Equal(due) && len(feed.Messages) == 0
		}
		if len(feed.Messages) > 0 {
			msg := feed.Messages[0]
			t.Logf("received %v notify=%v text=%s", msg.At.In(location), msg.Notify, msg.Text)
			if !rescheduled || len(feed.Messages) != 1 || msg.At.Before(due) || v.Enabled || !msg.Notify || !strings.Contains(msg.Text, "充电线") {
				t.Fatal("unexpected timing or delivery")
			}
			return
		}
		time.Sleep(500 * time.Millisecond)
	}
	t.Fatalf("no delivery, state %s", v.Last)
}

func TestAccountHomeRestoresChecksAndSeenMessages(t *testing.T) {
	f, r := newCheckFixture(t)
	r.Reminder = true
	var saved checkState
	f.check("PUT", "", r, 200, &saved)
	const path = "/v1/harness/companion-conversations/sync"
	page := func() accountTimeline {
		res := doJSON(t, f.h, "POST", path, dailyBriefFixtureToken, map[string]int{"cursor": 0})
		var p accountTimeline
		if res.Code != 200 || json.Unmarshal(res.Body.Bytes(), &p) != nil {
			t.Fatalf("sync status %d", res.Code)
		}
		return p
	}
	if page().Home != r.Conversation {
		t.Fatal("lost schedule context")
	}
	f.tick(*saved.Next)
	const other = "?conversation=11111111-1111-4111-8111-111111111112"
	var scoped, all checkFeed
	f.check("GET", other, nil, 200, &scoped)
	f.check("GET", other+"&scope=account", nil, 200, &all)
	if len(scoped.Items) != 0 || len(all.Items) != 1 || len(all.Messages) != 1 || all.Messages[0].Text != r.Goal {
		t.Fatal("wrong account or scoped feed")
	}
	f.check("POST", "/seen/"+all.Messages[0].ID, nil, 204, nil)
	timeline := page()
	if timeline.Home != r.Conversation || len(timeline.Messages) != 1 || timeline.Messages[0].ID != all.Messages[0].ID {
		t.Fatal("seen suppressed history")
	}
}

func TestCompanionWebShell(t *testing.T) {
	r := gin.New()
	registerCompanionWeb(r)
	for _, path := range []string{"/companion", "/companion/app.js", "/companion/app.css"} {
		w := httptest.NewRecorder()
		r.ServeHTTP(w, httptest.NewRequest("GET", path, nil))
		if w.Code != 200 || w.Body.Len() == 0 || w.Header().Get("Cache-Control") != "no-store" || !strings.Contains(w.Header().Get("Content-Security-Policy"), "frame-ancestors 'none'") {
			t.Fatal(path, w.Code)
		}
	}
}
