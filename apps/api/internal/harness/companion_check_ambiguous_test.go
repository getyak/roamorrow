package harness

import (
	"context"
	"encoding/json"
	"strings"
	"testing"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

// decisionEvent is one model answer, built from a map so a test never has to
// hand-write JSON.
func decisionEvent(t *testing.T, decision map[string]string) string {
	t.Helper()
	raw, err := json.Marshal(decision)
	if err != nil {
		t.Fatal(err)
	}
	return completeEvent(string(raw))
}

// The push worker can die between claiming a send and hearing back, and the
// server never replays such a send: its own record says the alert "may already
// have reached a device". A later wake-up must be told the same thing. A fact
// the server does not know must never be handed to the model as arrival, or
// the model will stay quiet about advice the traveler may never have seen.
func TestWakeUpIsToldWhenArrivalIsUnknown(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	attachCheckAPNs(t, s)
	f.check("PUT", "/devices/"+r.ID, map[string]any{"token": strings.Repeat("a3", 32), "enabled": true, "environment": "development"}, 204, nil)

	r.Mode, r.Minutes, r.At = "interval", 30, nil
	var v checkState
	f.check("PUT", "", r, 200, &v)
	if v.Next == nil {
		t.Fatal("the check was never scheduled")
	}
	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	const words = "最迟 16:55 出发。"
	if err = s.finishCheck(ctx, c, checkDecision{Outcome: "notify", Message: words}); err != nil {
		t.Fatal(err)
	}

	// The send never gets an answer.
	s.checkPush = func(context.Context, dailybrief.Delivery) briefPushOutcome {
		return briefPushOutcome{state: dailybrief.DeliveryUnknown}
	}
	if err = s.deliverCheck(ctx); err != nil {
		t.Fatal(err)
	}
	if _, reason, _ := lastPushAttempt(t, f); reason != checkPushUnknown {
		t.Fatalf("the alert is not recorded as ambiguous: %q", reason)
	}

	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Items) != 1 || feed.Items[0].Next == nil {
		t.Fatalf("the check did not come back for a second wake-up: %+v", feed.Items)
	}
	f.clock = *feed.Items[0].Next

	ts, w := newScriptedCheckWorker(t, decisionEvent(t, map[string]string{"outcome": "notify", "message": words}))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	c, err = s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}

	said, ok := checkRunFacts(t, <-w.runBody)["alreadySaid"].([]any)
	if !ok || len(said) != 1 {
		t.Fatalf("the second wake-up cannot see what it already said: %+v", said)
	}
	entry, _ := said[0].(map[string]any)
	if entry["reached"] != true {
		t.Fatalf("the server must still refuse to replay an ambiguous send: %+v", entry)
	}
	if delivery, _ := entry["delivery"].(string); !strings.Contains(delivery, "may already have reached a device") {
		t.Fatalf("the wake-up was told an arrival nobody knows: %+v", entry)
	}

	// The words stay unsent a second time: an ambiguous send is never replayed.
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 1 || feed.Messages[0].Text != words {
		t.Fatalf("an ambiguous send was replayed: %+v", feed.Messages)
	}
}
