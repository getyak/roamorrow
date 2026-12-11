package harness

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"
)

// scriptedModel replays one canned response per round and keeps every request,
// so a test can assert what the loop actually sent to the model.
type scriptedModel struct {
	responses []ChatResponse
	requests  []ChatRequest
}

func (m *scriptedModel) Chat(ctx context.Context, req ChatRequest) (ChatResponse, error) {
	m.requests = append(m.requests, req)
	if len(m.responses) == 0 {
		return ChatResponse{}, errors.New("harness: no scripted response")
	}
	next := m.responses[0]
	m.responses = m.responses[1:]
	return next, nil
}

func companionTestCall(id, name, arguments string) ToolCallReq {
	var call ToolCallReq
	call.ID = id
	call.Type = "function"
	call.Function.Name = name
	call.Function.Arguments = arguments
	return call
}

// A small tool result is passed to the model exactly as the tool produced it.
func TestBoundCompanionToolContentKeepsSmallResults(t *testing.T) {
	raw := json.RawMessage(`{"status":"ok","data":{"places":[{"id":"osm:node:1"}]}}`)
	if got := boundCompanionToolContent(raw); got != string(raw) {
		t.Fatalf("a small result must stay untouched, got %s", got)
	}
}

// A place list that exceeds the limit is shortened, never discarded: the model
// still sees the nearest places and the full count.
func TestBoundCompanionToolContentShortensPlaceLists(t *testing.T) {
	places := make([]map[string]any, 0, 60)
	for i := 0; i < 60; i++ {
		places = append(places, map[string]any{
			"id":              fmt.Sprintf("osm:node:%d", i),
			"name":            strings.Repeat("店", 20),
			"latitude":        31.2,
			"longitude":       121.4,
			"distance_meters": float64(i * 10),
			"maps_url":        "https://www.openstreetmap.org/node/1",
			"tags":            map[string]string{"opening_hours": "Mo-Su 07:30-22:00", "cuisine": "coffee_shop"},
		})
	}
	raw, err := json.Marshal(toolOK(map[string]any{"places": places, "radius_meters": 1000}, "openstreetmap"))
	if err != nil {
		t.Fatal(err)
	}
	if len(raw) <= companionToolContentLimit {
		t.Fatalf("the fixture must exceed the limit, got %d bytes", len(raw))
	}
	got := boundCompanionToolContent(raw)
	if len(got) > companionToolContentLimit {
		t.Fatalf("the shortened result must fit the limit, got %d bytes", len(got))
	}
	if strings.Contains(got, "result_too_large") {
		t.Fatal("a place list must not be replaced by an error")
	}
	var decoded map[string]any
	if err := json.Unmarshal([]byte(got), &decoded); err != nil {
		t.Fatalf("the shortened result must stay valid JSON: %v", err)
	}
	data, ok := decoded["data"].(map[string]any)
	if !ok {
		t.Fatalf("the shortened result must keep its data object, got %v", decoded["data"])
	}
	if total, ok := data["places_total"].(float64); !ok || int(total) != 60 {
		t.Fatalf("places_total must report the full list, got %v", data["places_total"])
	}
	kept, ok := data["places"].([]any)
	if !ok || len(kept) == 0 || len(kept) >= 60 {
		t.Fatalf("the shortened list must be shorter and not empty, got %d", len(kept))
	}
	first, ok := kept[0].(map[string]any)
	if !ok || first["id"] != "osm:node:0" {
		t.Fatalf("the nearest entry must survive, got %v", kept[0])
	}
}

// An oversized result that is not a place list still fails loudly.
func TestBoundCompanionToolContentRejectsOversizedOtherResults(t *testing.T) {
	raw := json.RawMessage(`{"status":"ok","data":{"note":"` + strings.Repeat("x", companionToolContentLimit) + `"}}`)
	if got := boundCompanionToolContent(raw); got != `{"status":"error","error":"result_too_large"}` {
		t.Fatalf("an oversized result without places must fail, got %s", got)
	}
}

func newCompanionLoopServer(model DeepSeekClient) *Server {
	return &Server{deepseek: model, now: func() time.Time { return time.Unix(0, 0).UTC() }}
}

// answeredCallIDs lists the tool messages of a transcript in order. The model
// API rejects a request whose assistant tool calls are not all answered.
func answeredCallIDs(transcript []ChatMsg) []string {
	ids := []string{}
	for _, msg := range transcript {
		if msg.Role == "tool" {
			ids = append(ids, msg.ToolCallID)
		}
	}
	return ids
}

func TestCompanionLoopAnswersEveryCallOfAParkedRound(t *testing.T) {
	model := &scriptedModel{responses: []ChatResponse{{
		ToolCalls: []ToolCallReq{
			companionTestCall("call_device", "get_current_location", "{}"),
			companionTestCall("call_other", "made_up_tool", "{}"),
		},
	}}}
	s := newCompanionLoopServer(model)
	state := &companionCheckpoint{Context: companionTurnContext{DeviceTools: []string{"get_current_location"}}}
	var parked *companionCheckpoint
	park := func(next companionCheckpoint) error { parked = &next; return nil }
	save := func(companionCheckpoint) error { return nil }

	_, err := s.runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "where am I", save, park)
	if !errors.Is(err, errCompanionWaiting) {
		t.Fatalf("expected the run to park on the device tool, got %v", err)
	}
	if parked == nil {
		t.Fatal("park was not called")
	}
	if parked.Pending == nil || parked.Pending.CallID != "call_device" {
		t.Fatalf("unexpected pending tool: %+v", parked.Pending)
	}
	// One call is pending, so the other one has to be answered already.
	answered := answeredCallIDs(parked.Transcript)
	if len(answered) != 1 || answered[0] != "call_other" {
		t.Fatalf("expected only the non-device call to be answered, got %v", answered)
	}
}

func TestCompanionLoopParksOnlyOneDeviceToolPerRound(t *testing.T) {
	model := &scriptedModel{responses: []ChatResponse{{
		ToolCalls: []ToolCallReq{
			companionTestCall("call_a", "get_current_location", "{}"),
			companionTestCall("call_b", "plan_route", `{"destination":"cafe"}`),
		},
	}}}
	s := newCompanionLoopServer(model)
	state := &companionCheckpoint{Context: companionTurnContext{
		DeviceTools: []string{"get_current_location", "plan_route"},
	}}
	var parked *companionCheckpoint
	park := func(next companionCheckpoint) error { parked = &next; return nil }
	save := func(companionCheckpoint) error { return nil }

	_, err := s.runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "route me", save, park)
	if !errors.Is(err, errCompanionWaiting) {
		t.Fatalf("expected the run to park, got %v", err)
	}
	if parked == nil || parked.Pending == nil || parked.Pending.CallID != "call_a" {
		t.Fatalf("expected the first device call to be pending, got %+v", parked)
	}
	var answer string
	for _, msg := range parked.Transcript {
		if msg.Role == "tool" && msg.ToolCallID == "call_b" {
			answer = msg.Content
		}
	}
	if !strings.Contains(answer, "one_device_tool_per_round") {
		t.Fatalf("the second device call must be answered with a refusal, got %q", answer)
	}
}

func TestCompanionLoopSpendsTheBudgetWithoutParking(t *testing.T) {
	calls := []ToolCallReq{}
	for i := 0; i <= companionMaxCallsPerRound; i++ {
		calls = append(calls, companionTestCall(fmt.Sprintf("call_%d", i), "get_current_location", "{}"))
	}
	model := &scriptedModel{responses: []ChatResponse{
		{ToolCalls: calls},
		{Content: "here is what I could verify"},
	}}
	s := newCompanionLoopServer(model)
	state := &companionCheckpoint{Context: companionTurnContext{DeviceTools: []string{"get_current_location"}}}
	parked := false
	park := func(companionCheckpoint) error { parked = true; return nil }
	save := func(companionCheckpoint) error { return nil }

	result, err := s.runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "where am I", save, park)
	if err != nil {
		t.Fatalf("expected the loop to finish, got %v", err)
	}
	if parked {
		t.Fatal("an over-budget round must not park on the device")
	}
	if result.Reply != "here is what I could verify" {
		t.Fatalf("unexpected reply %q", result.Reply)
	}
	if answered := answeredCallIDs(state.Transcript); len(answered) != len(calls) {
		t.Fatalf("every call of the round must be answered, got %d of %d", len(answered), len(calls))
	}
	last := model.requests[len(model.requests)-1]
	if len(last.Tools) != 0 {
		t.Fatal("the closing round must not offer tools")
	}
}

func TestCompanionLoopResumesAfterADeviceResult(t *testing.T) {
	model := &scriptedModel{responses: []ChatResponse{{Content: "you are near the cafe"}}}
	s := newCompanionLoopServer(model)
	state := &companionCheckpoint{
		Context: companionTurnContext{DeviceTools: []string{"get_current_location"}},
		Transcript: []ChatMsg{
			{Role: "system", Content: "prompt"},
			{Role: "user", Content: "where am I"},
			{Role: "assistant", ToolCalls: []ToolCallReq{companionTestCall("call_device", "get_current_location", "{}")}},
			{Role: "tool", ToolCallID: "call_device", Content: `{"status":"ok","data":{}}`},
		},
		Rounds: 1,
	}
	parked := false
	park := func(companionCheckpoint) error { parked = true; return nil }
	save := func(companionCheckpoint) error { return nil }

	result, err := s.runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "where am I", save, park)
	if err != nil {
		t.Fatalf("expected the resumed run to finish, got %v", err)
	}
	if parked {
		t.Fatal("a resumed run with an answered call must not park again")
	}
	if result.Reply != "you are near the cafe" {
		t.Fatalf("unexpected reply %q", result.Reply)
	}
	if len(model.requests) != 1 {
		t.Fatalf("expected exactly one model round, got %d", len(model.requests))
	}
	// The resumed request has to carry the device answer, otherwise the model
	// API rejects the unpaired tool call.
	sent := model.requests[0].Messages
	if len(sent) != 4 || sent[3].Role != "tool" || sent[3].ToolCallID != "call_device" {
		t.Fatalf("the resumed transcript lost the device answer: %+v", sent)
	}
}
