package harness

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// The one-sentence draft is a proposal the traveler confirms. It must come
// back as a draft, create nothing, and be unable to read or change a task
// beyond the timing it needs to avoid an overlap.
func TestPreviewProposesADraftAndCreatesNothing(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	var existing checkState
	f.check("PUT", "", r, 200, &existing)
	rows := func() int {
		t.Helper()
		var n int
		if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_checks WHERE owner_id=$1`, f.owner).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}

	ts, worker := newScriptedCheckWorker(t, completeEvent(`{"goal":"每天早上八点半，看看船票还在不在","mode":"daily","clock":"08:30","minutes":0,"reminder":false}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

	var draft checkRule
	f.check("POST", "/preview", map[string]any{"text": "每天早上八点半提醒我看看船票", "rule": r}, 200, &draft)
	if draft.Goal != "每天早上八点半，看看船票还在不在" || draft.Mode != "daily" || draft.Clock != "08:30" || !draft.Enabled || draft.Reminder {
		t.Fatalf("the draft does not carry the plan: %+v", draft)
	}
	if draft.ID != r.ID || draft.Conversation != r.Conversation || draft.Zone != r.Zone {
		t.Fatalf("the draft lost the task it would replace: %+v", draft)
	}
	if rows() != 1 {
		t.Fatalf("the preview created %d tasks", rows()-1)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Items) != 1 || feed.Items[0].Goal != r.Goal || feed.Items[0].Revision != existing.Revision {
		t.Fatalf("the preview changed the saved task: %+v", feed.Items)
	}

	body := <-worker.runBody
	for _, forbidden := range []string{"manage_check", "read_check_results", "check_travel_time", "check_place_status"} {
		if strings.Contains(body, forbidden) {
			t.Fatalf("the preview was offered %q: %s", forbidden, body)
		}
	}
	if !strings.Contains(body, "list_schedules") {
		t.Fatalf("the preview cannot see the schedules it must not overlap: %s", body)
	}
	if !strings.Contains(body, "每天早上八点半提醒我看看船票") {
		t.Fatalf("the traveler's own sentence did not reach the model: %s", body)
	}
}

// A plan that could never run must not come back as a draft the app would
// happily save.
func TestPreviewRefusesWhatCouldNeverRun(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	f.check("PUT", "", r, 200, nil)
	for _, scenario := range []struct {
		name string
		plan string
	}{
		{"unknown mode", `{"goal":"看看船票","mode":"weekly","clock":"08:30"}`},
		{"empty goal", `{"goal":"  ","mode":"daily","clock":"08:30"}`},
		{"once without a time", `{"goal":"看看船票","mode":"once","at":""}`},
		{"once with an unreadable time", `{"goal":"看看船票","mode":"once","at":"tomorrow"}`},
		{"once in the past", `{"goal":"看看船票","mode":"once","at":"2020-01-01T00:00:00Z"}`},
		{"interval without minutes", `{"goal":"看看船票","mode":"interval","minutes":0}`},
		{"a reminder that is not once", `{"goal":"看看船票","mode":"daily","clock":"08:30","reminder":true}`},
		{"daily without a clock", `{"goal":"看看船票","mode":"daily","clock":""}`},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			ts, _ := newScriptedCheckWorker(t, completeEvent(scenario.plan))
			s.cfg.DailyBriefWorkerURL = ts.URL
			s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
			f.check("POST", "/preview", map[string]any{"text": "提醒我看看船票", "rule": r}, 422, nil)
			var n int
			if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_checks WHERE owner_id=$1`, f.owner).Scan(&n); err != nil {
				t.Fatal(err)
			}
			if n != 1 {
				t.Fatalf("a refused preview left %d tasks", n)
			}
		})
	}
}

// The preview has no tool that could change a task, and a model that is down
// must not turn into a draft. Bad input never reaches the model at all.
func TestPreviewCannotChangeATaskAndSurvivesNoModel(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	var existing checkState
	f.check("PUT", "", r, 200, &existing)
	body := map[string]any{"text": "提醒我看看船票", "rule": r}

	// A model that reaches for a tool the preview does not have gets nothing:
	// the whole proposal is refused, and the task keeps its revision.
	reaching, _ := newScriptedCheckWorker(t,
		toolEvent("call-1", "manage_check", `{"id":"`+r.ID+`","revision":0,"action":"resolve"}`),
		completeEvent(`{"goal":"看看船票","mode":"daily","clock":"08:30"}`),
	)
	s.cfg.DailyBriefWorkerURL = reaching.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	f.check("POST", "/preview", body, 502, nil)
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Items) != 1 || feed.Items[0].Revision != existing.Revision || feed.Items[0].Resolved != nil {
		t.Fatalf("the preview changed a task: %+v", feed.Items)
	}

	// The worker is down: no draft, and still nothing created.
	down := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(500) }))
	defer down.Close()
	s.cfg.DailyBriefWorkerURL = down.URL
	f.check("POST", "/preview", body, 502, nil)
	var n int
	if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_checks WHERE owner_id=$1`, f.owner).Scan(&n); err != nil {
		t.Fatal(err)
	}
	if n != 1 {
		t.Fatalf("a preview without a model left %d tasks", n)
	}

	// Bad input never reaches the model.
	unknownZone := r
	unknownZone.Zone = "Mars/Olympus"
	for _, bad := range []map[string]any{
		{"text": "   ", "rule": r},
		{"text": strings.Repeat("字", 1201), "rule": r},
		{"text": "提醒我看看船票", "rule": unknownZone},
	} {
		f.check("POST", "/preview", bad, 400, nil)
	}
}
