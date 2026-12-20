package harness

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestCompanionExpiredFixResumesSelectedOperation(t *testing.T) {
	var requests atomic.Int32
	provider := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		q := r.FormValue("data")
		if !strings.Contains(q, "(around:1200,35.011600,135.768100)") || !strings.Contains(q, "cafe") {
			t.Error("wrong center or changed constraints")
		}
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"version":0.6,"elements":[{"type":"node","id":1,"lat":35.0117,"lon":135.7682,"tags":{"name":"Test Cafe","amenity":"cafe"}}]}`)
	}))
	defer provider.Close()
	original := http.DefaultTransport
	http.DefaultTransport = provider.Client().Transport
	t.Cleanup(func() { http.DefaultTransport = original })
	for _, tc := range []struct {
		test, receipt string
		success       bool
	}{
		{"fresh", `{"status":"ok","latitude":35.0116,"longitude":135.7681,"expires_at":"2026-12-16T00:01:00Z"}`, true},
		{"manual", `{"status":"ok","manual":true,"name":"Kyoto","latitude":35.0116,"longitude":135.7681}`, true},
		{"revoked", `{"status":"denied"}`, false},
		{"unavailable", `{"status":"unavailable"}`, false},
		{"replayed", `{"status":"ok","latitude":35.0116,"longitude":135.7681,"expires_at":"2026-12-16T00:00:14Z"}`, false},
	} {
		t.Run(tc.test, func(t *testing.T) {
			requests.Store(0)
			now := time.Date(2026, 12, 16, 0, 0, 0, 0, time.UTC)
			search := companionTestCall("chosen_search", "search_places", `{"categories":["cafe"],"radius_meters":1200}`)
			model := &scriptedModel{responses: []ChatResponse{{ToolCalls: []ToolCallReq{companionTestCall("initial_fix", locationTool, `{"purpose":"nearby"}`)}}, {ToolCalls: []ToolCallReq{search}}, {Content: "Done"}}}
			s := newCompanionLoopServer(model)
			s.now = func() time.Time { return now }
			s.cfg.DailyBriefOverpassURL = provider.URL
			state := companionCheckpoint{Context: companionTurnContext{CatalogVersion: 2, DeviceTools: []string{locationTool}}}
			save := func(companionCheckpoint) error { return nil }
			execute := func() error {
				_, err := s.runCompanionTurn(context.Background(), Identity{ID: "owner"}, &state, nil, "nearby coffee", save, save)
				return err
			}
			if !errors.Is(execute(), errCompanionWaiting) || state.Pending.CallID != "initial_fix" {
				t.Fatal("initial origin")
			}
			state.acceptDeviceReceipt(json.RawMessage(`{"status":"ok","latitude":1.2,"longitude":2.1,"expires_at":"2026-12-16T00:00:15Z"}`), now)
			now = now.Add(43 * time.Second)
			if !errors.Is(execute(), errCompanionWaiting) || state.Pending == nil || state.Pending.Name != locationTool || state.Pending.CallID == "initial_fix" || state.AfterFix == nil || state.AfterFix.ID != search.ID {
				t.Fatal("search not parked for fresh origin")
			}
			if requests.Load() != 0 || len(model.requests) != 2 {
				t.Fatal("stale fix used or model retried")
			}
			// Simulate restoring the encrypted checkpoint after a worker restart.
			data, err := json.Marshal(state)
			if err != nil {
				t.Fatal(err)
			}
			state = companionCheckpoint{}
			if err = json.Unmarshal(data, &state); err != nil {
				t.Fatal(err)
			}
			state.acceptDeviceReceipt(json.RawMessage(tc.receipt), now)
			if err := execute(); err != nil {
				t.Fatal(err)
			}
			if len(model.requests) != 3 || state.Rounds != 3 || state.AfterFix != nil || state.Pending != nil || state.DeviceResumes != 2 {
				t.Fatal("extra decision round or incomplete operation")
			}
			if !slices.Equal(answeredCallIDs(state.Transcript), []string{"initial_fix", search.ID}) {
				t.Fatal("unmatched tool receipt")
			}
			if tc.success {
				if requests.Load() != 1 || state.Cards == nil || len(state.Cards.Places) == 0 {
					t.Fatal("expected one provider request and place card")
				}
			} else if requests.Load() != 0 || state.Context.Location != nil || state.Cards != nil {
				t.Fatal("used a rejected origin")
			}
			if tc.test == "revoked" && (slices.Contains(state.Context.DeviceTools, locationTool) || !strings.Contains(toolAnswer(state.Transcript, search.ID), "location_denied")) {
				t.Fatal("refusal ignored")
			}
		})
	}
}

func TestCompanionRefreshRouteRespectsExplicitOrigins(t *testing.T) {
	now := time.Now().UTC()
	state := companionCheckpoint{Context: companionTurnContext{CatalogVersion: 2, DeviceTools: []string{locationTool, "plan_route"}}}
	args := json.RawMessage(`{"destination":"Kyoto Station"}`)
	if state.routeNeedsFix(args, now) {
		t.Fatal("requested unbound GPS")
	}
	state.RouteBound = true
	if state.routeNeedsFix(json.RawMessage(`{"origin":"Kyoto","destination":"Osaka"}`), now) {
		t.Fatal("overrode explicit origin")
	}
	expires := now.Add(5 * time.Second)
	state.Context.OriginExpiresAt = &expires
	if state.routeNeedsFix(args, now) || !state.routeNeedsFix(args, expires) {
		t.Fatal("route freshness check")
	}
	state.Context.PrivateEvidence = true
	if state.routeNeedsFix(args, expires) {
		t.Fatal("refresh after a private read")
	}
	state.Context.PrivateEvidence = false
	state.Context.DeviceTools = []string{"plan_route"}
	if state.routeNeedsFix(args, expires) {
		t.Fatal("refreshed without device capability")
	}
}
