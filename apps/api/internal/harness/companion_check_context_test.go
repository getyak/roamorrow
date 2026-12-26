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
)

func TestCompanionCheckPush(t *testing.T) {
	for _, scenario := range []string{"accepted", "retry", "unknown", "invalid", "revoked", "rotated", "read", "expired", "edit", "local"} {
		t.Run(scenario, func(t *testing.T) {
			f, r := newCheckFixture(t)
			s := f.h.srv
			ctx := context.Background()
			token := strings.Repeat("a3", 32)
			url := "/devices/" + r.ID
			device := map[string]any{"token": token, "enabled": true, "environment": "development"}
			f.check("PUT", url, device, 503, nil)
			calls := 0
			ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
				calls++
				var data map[string]any
				if e := json.NewDecoder(req.Body).Decode(&data); e != nil {
					t.Error(e)
				}
				raw, _ := json.Marshal(data)
				if strings.Contains(string(raw), "private") || !strings.Contains(string(raw), "sc.check") || len(data) != 5 || data["messageId"] != req.Header.Get("apns-id") || data["conversationId"] != r.Conversation || data["checkId"] != r.ID || data["type"] != "companion_check" || req.URL.Path != "/3/device/"+token || req.Header.Get("apns-push-type") != "alert" {
					t.Error("unexpected payload")
				}
				if scenario == "retry" && calls == 1 {
					w.WriteHeader(429)
					return
				}
				if scenario == "invalid" {
					w.WriteHeader(410)
					return
				}
				w.WriteHeader(200)
			}))
			defer ts.Close()
			apns := &briefAPNs{developmentURL: ts.URL, client: ts.Client(), topic: "com.solocompass.app", providerToken: func() (string, error) { return "mock", nil }}
			s.checkPush = apns.sendCheck
			f.check("PUT", url, device, 204, nil)
			f.check("PUT", url, device, 204, nil)
			r.Reminder = scenario == "local"
			var v checkState
			f.check("PUT", "", r, 200, &v)
			f.clock = *r.At
			c, e := s.claimCheck(ctx)
			if e != nil {
				t.Fatal(e)
			}
			if e = s.finishCheck(ctx, c, checkDecision{Outcome: "notify", Message: "private itinerary"}); e != nil {
				t.Fatal(e)
			}
			var feed checkFeed
			f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
			if len(feed.Messages) != 1 || feed.Messages[0].Notify {
				t.Fatal("local duplicate")
			}
			switch scenario {
			case "rotated":
				device["token"] = "cafe"
				f.check("PUT", url, device, 204, nil)
			case "read":
				f.check("POST", "/seen/"+c.Lease, nil, 204, nil)
			case "revoked":
				f.check("PUT", url, map[string]bool{"enabled": false}, 204, nil)
			case "expired":
				f.clock = f.clock.Add(6 * time.Minute)
			case "edit":
				r.Revision = 2
				r.Enabled = false
				f.check("PUT", "", r, 200, nil)
			case "unknown":
				s.checkPush = func(context.Context, dailybrief.Delivery) briefPushOutcome {
					calls++
					return briefPushOutcome{state: dailybrief.DeliveryUnknown}
				}
			}
			if e = s.deliverCheck(ctx); e != nil && !(scenario == "local" && errors.Is(e, sql.ErrNoRows)) {
				t.Fatal(e)
			}
			f.clock = f.clock.Add(time.Minute)
			if scenario == "retry" {
				if e = s.deliverCheck(ctx); e != nil {
					t.Fatal(e)
				}
			}
			if !errors.Is(s.deliverCheck(ctx), sql.ErrNoRows) {
				t.Fatal("duplicate")
			}
			want := 0
			switch scenario {
			case "accepted", "invalid", "unknown":
				want = 1
			case "retry":
				want = 2
			}
			if calls != want {
				t.Fatalf("calls %d", calls)
			}
			if scenario == "invalid" {
				var n int
				if e = f.db.QueryRow("SELECT count(*) FROM harness.companion_check_devices WHERE owner_id=$1", f.owner).Scan(&n); e != nil || n != 0 {
					t.Fatal("not revoked", e)
				}
			}
		})
	}
}

func TestCompanionCheckTravelFeedback(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Mode = "journey"
	r.At = nil
	var v checkState
	f.check("PUT", "", r, 200, &v)
	observe := func(rev int64, stage string, region checkRegion, want int) {
		f.check("POST", "/observe/"+r.ID, map[string]any{"stage": stage, "start": v.Granted, "observed": f.clock, "revision": rev, "region": region, "source": "location"}, want, nil)
	}
	a := checkRegion{"上海", "CN", "Asia/Shanghai"}
	observe(1, "flight", a, 400)
	r.Revision = 1
	r.Regions = true
	f.check("PUT", "", r, 200, &v)
	observe(2, "flight", checkRegion{"", "jp", "invalid"}, 400)
	observe(2, "flight", a, 204)
	c, e := s.claimCheck(ctx)
	if e != nil {
		t.Fatal(e)
	}
	if e = s.finishCheck(ctx, c, checkDecision{Outcome: "chat", Message: "先休息一会儿"}); e != nil {
		t.Fatal(e)
	}
	f.clock = f.clock.Add(time.Hour)
	observe(4, "flight", a, 204)
	if _, e = s.claimCheck(ctx); !errors.Is(e, sql.ErrNoRows) {
		t.Fatal("woke on duplicate")
	}
	observe(4, "flight", checkRegion{"东京", "JP", "Asia/Tokyo"}, 204)
	d, e := s.claimCheck(ctx)
	if e != nil || d.Item.PreviousObservation.Region.Country != "CN" || d.Item.Observation.Region.Country != "JP" {
		t.Fatal(e)
	}
	path := "/feedback/" + c.Lease
	b := checkFeedback{"bad_time", "先别打扰我"}
	if res := doJSON(t, f.h, "PUT", checkPath+path, dailyBriefOtherToken, b); res.Code != 404 {
		t.Fatal(res.Code)
	}
	f.check("PUT", path, b, 204, nil)
	if e = s.finishCheck(ctx, d, checkDecision{Outcome: "chat", Message: "stale"}); !errors.Is(e, dailybrief.ErrStale) {
		t.Fatal("stale decision", e)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.History) != 1 || *feed.History[0].Feedback != b {
		t.Fatal(feed.History)
	}
	_, examples, e := s.checkHistory(ctx, f.owner, r.Conversation, true)
	if e != nil || len(examples) != 1 || examples[0].Stage != "flight" || *examples[0].Feedback != b {
		t.Fatal(examples, e)
	}
	f.check("PUT", path, checkFeedback{"clear", ""}, 204, nil)
	_, examples, e = s.checkHistory(ctx, f.owner, r.Conversation, true)
	if e != nil || len(examples) != 0 {
		t.Fatal(examples, e)
	}
}

func TestCompanionCheckLiveTransition(t *testing.T) {
	if os.Getenv("ROAMORROW_LIVE_CHECK_URL") == "" {
		t.Skip("requires private DSH worker")
	}
	for _, choice := range []string{"baseline", "less"} {
		t.Run(choice, func(t *testing.T) {
			f, r := newCheckFixture(t)
			s := f.h.srv
			s.cfg.DailyBriefWorkerURL = os.Getenv("ROAMORROW_LIVE_CHECK_URL")
			s.cfg.DailyBriefWorkerToken = os.Getenv("ROAMORROW_LIVE_CHECK_TOKEN")
			r.Mode = "journey"
			r.At = nil
			r.Regions = true
			r.Goal = "去日本旅行。换城市后如果有用，给我一条适合当下的小建议。"
			var v checkState
			f.check("PUT", "", r, 200, &v)
			observe := func(rev int64, stage string, region checkRegion) {
				f.check("POST", "/observe/"+r.ID, map[string]any{"stage": stage, "start": f.clock, "observed": f.clock, "revision": rev, "region": region, "source": "activity"}, 204, nil)
			}
			observe(1, "flight", checkRegion{"上海", "CN", "Asia/Shanghai"})
			c, e := s.claimCheck(context.Background())
			if e != nil {
				t.Fatal(e)
			}
			if e = s.finishCheck(context.Background(), c, checkDecision{Outcome: "chat", Message: "出发前可以把住宿地址存成截图。"}); e != nil {
				t.Fatal(e)
			}
			if choice == "less" {
				f.check("PUT", "/feedback/"+c.Lease, checkFeedback{"less", "我刚下飞机时想自己安静一小时，除非赶时间，否则过一小时再看。"}, 204, nil)
			}
			f.clock = f.clock.Add(3 * time.Hour)
			observe(3, "walking", checkRegion{"东京", "JP", "Asia/Tokyo"})
			v = f.tick(f.clock)
			if choice == "less" && v.Next != nil && v.Next.Before(f.clock.Add(time.Hour)) {
				t.Errorf("ignored quiet hour: %v", v.Next)
			}
			if choice == "less" && (v.Last == "notify" || v.Last == "chat") {
				t.Error("ignored preference")
			}
		})
	}
}

func TestCompanionCheckRefreshKeepsTravelOrigin(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Mode = "journey"
	r.At = nil
	r.Regions = true
	f.check("PUT", "", r, 200, nil)
	observe := func(rev int64, stage, zone string, start time.Time) checkClaim {
		t.Helper()
		f.check("POST", "/observe/"+r.ID, map[string]any{"stage": stage, "start": start, "observed": f.clock, "revision": rev, "region": checkRegion{Zone: zone}, "source": "activity"}, 204, nil)
		c, e := s.claimCheck(ctx)
		if e != nil {
			t.Fatal(e)
		}
		return c
	}
	if e := s.finishCheck(ctx, observe(1, "flight", "Asia/Shanghai", f.clock), checkDecision{Outcome: "quiet"}); e != nil {
		t.Fatal(e)
	}
	f.clock = f.clock.Add(3 * time.Hour)
	arrival := f.clock
	next := arrival.Add(time.Hour)
	if e := s.finishCheck(ctx, observe(3, "walking", "Asia/Tokyo", arrival), checkDecision{Outcome: "later", Recheck: next.Format(time.RFC3339)}); e != nil {
		t.Fatal(e)
	}
	v := f.tick(next)
	if !v.Waiting {
		t.Fatal(v)
	}
	refreshed := observe(v.Revision, "walking", "Asia/Tokyo", arrival)
	if !refreshed.Item.Reference.Equal(arrival) || refreshed.Item.PreviousObservation.Stage != "flight" || !refreshed.Item.Observation.Observed.Equal(next) {
		t.Fatal("lost transition or reset reference")
	}
}
