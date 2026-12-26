package harness

import (
	"strings"
	"testing"
)

// A wake-up that cannot see the daily brief repeats it. The summary is
// bounded: what the brief suggested, not its raw report or visit trail.
func TestCompanionCheckSeesWhatTheBriefAlreadySaid(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	r.Mode = "interval"
	r.Minutes = 1
	r.At = nil
	var v checkState
	f.check("PUT", "", r, 200, &v)

	content := `{"yesterday":{"date":"2026-12-20","coverage":"partial","visits":[]},
 "suggestions":[{"kind":"cafe_option","text":"Consider 河坊街咖啡 for a coffee stop.","source":"overpass"}],
 "cafes":[{"id":"c1","name":"河坊街咖啡","source":"overpass"}],"missing":[]}`
	if _, err := f.db.Exec(`INSERT INTO harness.daily_brief_reports(owner_id,id,local_date,time_zone,destination,include_footprints,content,created_at)
 VALUES($1,$2,'2026-12-21','Asia/Shanghai','杭州',false,$3,$4)`, f.owner, "11111111-2222-4333-8444-555555555555", content, f.clock); err != nil {
		t.Fatal(err)
	}

	ts, worker := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet"}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	f.tick(*v.Next)

	run := <-worker.runBody
	for _, want := range []string{"recentBriefs", "河坊街咖啡", "coffee stop", "杭州"} {
		if !strings.Contains(run, want) {
			t.Fatalf("the wake-up never saw %q: %s", want, run)
		}
	}
	// The visit trail of the brief must not leak into the prompt.
	if strings.Contains(run, "visits") {
		t.Fatalf("the raw report reached the prompt: %s", run)
	}
}
