package harness

import (
	"context"
	"fmt"
	"strings"
	"testing"
	"time"
)

// A reaction belongs to the goal it was given on. "Less" on a cafe
// suggestion must never read as a verdict on the ferry reminder that runs
// later in the same conversation.
func TestCompanionCheckFeedbackStaysWithItsGoal(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()

	cafeAt := f.clock.Add(time.Minute)
	cafe := r
	cafe.Goal = "在咖啡馆专注工作时别打扰我"
	cafe.At = &cafeAt
	var cafeState checkState
	f.check("PUT", "", cafe, 200, &cafeState)

	ferryAt := f.clock.Add(2 * time.Minute)
	ferry := r
	ferry.ID = checkSiblingID
	ferry.Goal = "晚上赶船，算好最迟出发时间"
	ferry.At = &ferryAt
	var ferryState checkState
	f.check("PUT", "", ferry, 200, &ferryState)

	wakeAt := f.clock.Add(3 * time.Minute)
	wake := r
	wake.ID = "2b7d1c64-3a58-4f0e-9b21-6c8f0d5e4a77"
	wake.Goal = "去码头路上变慢就重算出发时间"
	wake.At = &wakeAt
	var wakeState checkState
	f.check("PUT", "", wake, 200, &wakeState)

	emit := func(at time.Time, message string) string {
		t.Helper()
		f.clock = at
		c, e := s.claimCheck(ctx)
		if e != nil {
			t.Fatal(e)
		}
		if e = s.finishCheck(ctx, c, checkDecision{Outcome: "chat", Message: message}); e != nil {
			t.Fatal(e)
		}
		return c.Lease
	}
	cafeResult := emit(cafeAt, "附近有一家安静的书店")
	f.check("PUT", "/feedback/"+cafeResult, checkFeedback{"less", "这种建议少一点"}, 204, nil)
	emit(ferryAt, "该出发去码头了")

	_, examples, err := s.checkHistory(ctx, f.owner, r.Conversation, true)
	if err != nil || len(examples) != 1 {
		t.Fatalf("examples %+v %v", examples, err)
	}
	if ex := examples[0]; ex.CheckID != cafe.ID || ex.Goal != cafe.Goal || ex.Feedback == nil || ex.Feedback.Choice != "less" {
		t.Fatalf("the reaction lost the goal it was given on: %+v", ex)
	}

	// The next wake-up sees the reaction labeled, next to a goal of its own.
	ts, worker := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet"}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	f.tick(wakeAt)
	body := <-worker.runBody
	// The facts travel as a JSON string inside the request, so match the text.
	for _, want := range []string{cafe.ID, cafe.Goal} {
		if !strings.Contains(body, want) {
			t.Fatalf("the wake-up never saw %q: %s", want, body)
		}
	}
	if strings.Contains(body, ferry.Goal) {
		t.Fatalf("the reaction was attributed to a goal it was never given on: %s", body)
	}
}

// The model reads the newest reactions only. A long trip must not turn one
// wake-up into a transcript, while the owner keeps every example to edit.
func TestCompanionCheckFeedbackCapsTheModelView(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	total := checkExampleCap + 3
	for i := 0; i < total; i++ {
		at := f.clock.Add(time.Minute)
		rule := r
		rule.ID = fmt.Sprintf("11111111-1111-4111-8111-%012d", i)
		rule.Goal = fmt.Sprintf("goal %02d", i)
		rule.At = &at
		var v checkState
		f.check("PUT", "", rule, 200, &v)
		f.clock = at
		c, e := s.claimCheck(ctx)
		if e != nil {
			t.Fatal(e)
		}
		if e = s.finishCheck(ctx, c, checkDecision{Outcome: "chat", Message: fmt.Sprintf("note %02d", i)}); e != nil {
			t.Fatal(e)
		}
		f.check("PUT", "/feedback/"+c.Lease, checkFeedback{"bad_time", ""}, 204, nil)
	}

	_, examples, err := s.checkHistory(ctx, f.owner, r.Conversation, true)
	if err != nil {
		t.Fatal(err)
	}
	if len(examples) != checkExampleCap {
		t.Fatalf("the model saw %d of %d reactions", len(examples), total)
	}
	if examples[0].Goal != fmt.Sprintf("goal %02d", total-1) {
		t.Fatalf("newest first: %+v", examples[0])
	}
	if last := examples[len(examples)-1]; last.Goal != fmt.Sprintf("goal %02d", total-checkExampleCap) {
		t.Fatalf("oldest kept: %+v", last)
	}
	for _, ex := range examples {
		if ex.CheckID == "" || ex.Goal == "" {
			t.Fatalf("unlabeled reaction: %+v", ex)
		}
	}

	// Every example stays editable for the owner who gave it.
	history, _, err := s.checkHistory(ctx, f.owner, r.Conversation, false)
	if err != nil || len(history) != total {
		t.Fatalf("owner view %d %v", len(history), err)
	}
}
