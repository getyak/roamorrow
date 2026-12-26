package harness

import (
	"testing"
	"time"
)

// seedBrief writes one daily brief for this traveler, with the delivery rows
// it left behind. No status at all means the brief was written but never
// sent as an alert.
func seedBrief(t *testing.T, f *dailyBriefPostgresFixture, id string, at time.Time, statuses ...string) {
	t.Helper()
	const content = `{"yesterday":{"date":"2026-12-20","coverage":"partial","visits":[]},
 "suggestions":[{"kind":"cafe_option","text":"Consider 河坊街咖啡 for a coffee stop.","source":"overpass"}],
 "cafes":[{"id":"c1","name":"河坊街咖啡","source":"overpass"}],"missing":[]}`
	if _, err := f.db.Exec(`INSERT INTO harness.daily_brief_reports(owner_id,id,local_date,time_zone,destination,include_footprints,content,created_at)
 VALUES($1,$2,'2026-12-21','Asia/Shanghai','杭州',false,$3,$4)`, f.owner, id, content, at); err != nil {
		t.Fatal(err)
	}
	for _, status := range statuses {
		if _, err := f.db.Exec(`INSERT INTO harness.daily_brief_outbox(owner_id,report_id,device_id,device_binding_id,schedule_revision,status,available_at,expires_at)
 VALUES($1,$2,gen_random_uuid(),gen_random_uuid(),1,$3,$4,$5)`, f.owner, id, status, at, at.Add(time.Hour)); err != nil {
			t.Fatal(err)
		}
	}
}

// The daily brief is the other channel that speaks to this traveler. Only
// what it actually delivered counts as said: a brief whose alert never
// reached a device has told nobody anything, and a check that says the same
// thing is keeping a promise, not saying it twice.
func TestOnlyABriefThatReachedIsTreatedAsSaid(t *testing.T) {
	const advice = "Consider 河坊街咖啡 for a coffee stop!"
	for _, tc := range []struct {
		name     string
		statuses []string
		reached  bool
		state    string
	}{
		{"accepted", []string{"accepted"}, true, "its alert was accepted for a device"},
		{"on its way", []string{"pending"}, true, "its alert is on its way to a device"},
		{"ambiguous", []string{"unknown"}, false, "its alert may already have reached a device"},
		{"failed", []string{"failed"}, false, "its alert never reached a device"},
		{"never sent", nil, false, "it was never sent as an alert"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f, r := newCheckFixture(t)
			r.Goal = "晚上赶船，算好最迟出发时间"
			r.Mode, r.Minutes, r.At = "interval", 30, nil
			r.Reminder = false
			var v checkState
			f.check("PUT", "", r, 200, &v)
			if v.Next == nil {
				t.Fatal("the check was never scheduled")
			}
			seedBrief(t, f, "11111111-2222-4333-8444-555555555555", v.Next.Add(-20*time.Minute), tc.statuses...)

			id, outcome, facts := nearRepeatWake(t, f, *v.Next, "notify", advice)
			briefs, ok := facts["recentBriefs"].([]any)
			if !ok || len(briefs) != 1 {
				t.Fatalf("the wake-up cannot see the brief: %+v", facts["recentBriefs"])
			}
			brief, _ := briefs[0].(map[string]any)
			if brief["reached"] != tc.reached {
				t.Fatalf("the brief is described as reached=%v: %+v", brief["reached"], brief)
			}
			if delivery, _ := brief["delivery"].(string); delivery != tc.state {
				t.Fatalf("the brief's arrival is described as %q: %+v", delivery, brief)
			}

			entries := checkTraceEntries(t, f, id)
			if tc.reached {
				if outcome != "quiet" {
					t.Fatalf("a check repeated what the brief already delivered: %s", outcome)
				}
				want := "the daily brief already told the traveler this 20 minutes ago and " + tc.state + ", so nothing was sent again"
				if !hasCheckTrace(entries, "decision", "quiet", want) {
					t.Fatalf("the silence has no recorded reason: %+v", entries)
				}
				return
			}
			if outcome != "notify" {
				t.Fatalf("a check was silenced by a brief that never arrived: %s", outcome)
			}
			if n := nearRepeatDelivered(t, f); n != 1 {
				t.Fatalf("the advice was delivered %d times", n)
			}
			for _, entry := range entries {
				if entry.Name == "decision" && entry.Status == "quiet" {
					t.Fatalf("a delivered check was recorded as a silence: %+v", entries)
				}
			}
		})
	}
}
