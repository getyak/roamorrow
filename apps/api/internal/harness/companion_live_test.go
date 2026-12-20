package harness

import (
	"context"
	"os"
	"testing"
	"time"
)

// Explicit opt-in: a real model call using a synthetic turn, no account data.
func TestLiveCompanionJournalSelection(t *testing.T) {
	token := os.Getenv("ROAMORROW_LIVE_TEST_PEER")
	if token == "" {
		t.Skip("requires a disposable loopback worker")
	}
	relay := newAgentModelRelay("http://127.0.0.1:19487", token)
	if relay == nil {
		t.Fatal("invalid test relay configuration")
	}
	state := companionCheckpoint{Context: companionTurnContext{Locale: "zh-Hans", TimeZone: "Asia/Singapore", DeviceTools: []string{"plan_route", "present_place", "save_place", "manage_follow_up", "recall_memory"}}}
	state.Context.enablePresentations()
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	save := func(companionCheckpoint) error { return nil }
	srv := newCompanionLoopServer(relay)
	result, err := srv.runCompanionTurn(ctx, Identity{ID: "synthetic"}, &state, nil, "您能看到我的轨迹吗？", save, save)
	if err != nil {
		t.Fatalf("model turn failed after %d rounds: %v", state.Rounds, err)
	}
	t.Logf("catalog=%d rounds=%d", len(companionToolSpecs(state.Context, srv.availableCompanionTools(state.Context))), state.Rounds)
	for _, call := range result.Trace {
		t.Logf("tool=%s status=%s", call.Name, call.Status)
		if call.Name == journalView && call.Status == "scheduled" {
			return
		}
	}
	t.Fatal("missing device journal presentation")
}
