package harness

import (
	"strings"
	"testing"
	"time"
)

// A stage name is not evidence. Every wake-up must be told where the signal
// came from, how old it is, and what that source cannot establish.
func TestCompanionCheckSignalStatesItsLimits(t *testing.T) {
	for _, tc := range []struct{ source, limit string }{
		{"visit", "confirmed stay"},
		{"timezone", "border crossing"},
		{"activity", "transport mode"},
	} {
		t.Run(tc.source, func(t *testing.T) {
			f, r := newCheckFixture(t)
			s := f.h.srv
			r.Mode = "journey"
			r.At = nil
			r.Regions = true
			var v checkState
			f.check("PUT", "", r, 200, &v)
			f.check("POST", "/observe/"+r.ID, map[string]any{
				"stage": "stop", "start": f.clock.Add(-time.Hour), "observed": f.clock,
				"revision": v.Revision, "region": checkRegion{Zone: "Asia/Shanghai"}, "source": tc.source,
			}, 204, nil)
			ts, worker := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet"}`))
			s.cfg.DailyBriefWorkerURL = ts.URL
			s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
			f.tick(f.clock)
			run := <-worker.runBody
			for _, want := range []string{"sourceMeaning", "observedAgeSeconds", "cannotEstablish", tc.limit} {
				if !strings.Contains(run, want) {
					t.Fatalf("the wake-up never saw %q: %s", want, run)
				}
			}
		})
	}
}
