package harness

import (
	"context"
	"encoding/json"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

// A silence the server decides on its own — a check that arrived too late, a
// journey check with no fresh evidence — is still a judgment, and it has to
// leave one behind.
func TestServerDecidedSilencesKeepTheirJudgment(t *testing.T) {
	// readBack returns the outcome and recorded reason of this conversation's
	// latest result.
	readBack := func(t *testing.T, f *dailyBriefPostgresFixture, conversation string) (string, string) {
		t.Helper()
		s := f.h.srv
		out, err := checkResultsTool.run(context.Background(), &toolEnv{s: s, ident: Identity{ID: f.owner}, forModel: true, check: &checkRunContext{conversation: conversation}}, json.RawMessage(`{}`))
		if err != nil || out.Status != "ok" {
			t.Fatalf("read_check_results: %v %+v", err, out)
		}
		raw, _ := json.Marshal(out.Data)
		var payload struct {
			Results []struct {
				Outcome string `json:"outcome"`
				Reason  string `json:"reason"`
			} `json:"results"`
		}
		if err := json.Unmarshal(raw, &payload); err != nil {
			t.Fatal(err)
		}
		if len(payload.Results) != 1 {
			t.Fatalf("expected exactly one result, got %s", raw)
		}
		return payload.Results[0].Outcome, payload.Results[0].Reason
	}

	t.Run("waiting for evidence", func(t *testing.T) {
		f, r := newCheckFixture(t)
		s := f.h.srv
		ctx := context.Background()
		r.Mode = "journey"
		r.At = nil
		var v checkState
		f.check("PUT", "", r, 200, &v)
		f.check("POST", "/observe/"+r.ID, map[string]any{"stage": "cafe", "start": f.clock.Add(-time.Hour), "observed": f.clock, "revision": v.Revision}, 204, nil)

		// Three minutes later the observation is too old to act on. No worker
		// is configured here, so a run that reached the model would fail:
		// returning nil proves the model was never asked.
		f.clock = f.clock.Add(3 * time.Minute)
		c, err := s.claimCheck(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if err = s.runCheck(ctx, c); err != nil {
			t.Fatalf("the wake-up was not decided by the server alone: %v", err)
		}
		outcome, reason := readBack(t, f, r.Conversation)
		if outcome != "waiting" || reason == "" {
			t.Fatalf("the wait left no judgment: outcome=%q reason=%q", outcome, reason)
		}
		var feed checkFeed
		f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
		if len(feed.Messages) != 0 {
			t.Fatalf("a wait wrote to the conversation: %+v", feed.Messages)
		}
	})

	t.Run("too late to decide", func(t *testing.T) {
		f, r := newCheckFixture(t)
		s := f.h.srv
		ctx := context.Background()
		at := f.clock.Add(time.Minute)
		r.At = &at
		var v checkState
		f.check("PUT", "", r, 200, &v)

		f.clock = at.Add(dailybrief.LateWindow + time.Minute)
		c, err := s.claimCheck(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if err = s.runCheck(ctx, c); err != nil {
			t.Fatalf("an expired check was not decided by the server alone: %v", err)
		}
		outcome, reason := readBack(t, f, r.Conversation)
		if outcome != "expired" || reason == "" {
			t.Fatalf("the expiry left no judgment: outcome=%q reason=%q", outcome, reason)
		}
	})
}
