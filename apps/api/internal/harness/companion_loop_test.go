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

// stubCompanionServerTool replaces one registered server tool with a stub
// that counts its executions, so a test can see which calls really ran.
func stubCompanionServerTool(t *testing.T, name string, ran *int) {
	t.Helper()
	original := companionToolRegistry[name]
	companionToolRegistry[name] = &toolDef{
		name:        name,
		description: "test stub",
		inputSchema: noArgSchema,
		run: func(ctx context.Context, e *toolEnv, args json.RawMessage) (ToolResult, error) {
			*ran++
			return toolOK(map[string]any{"stub": true}, "companion_stub"), nil
		},
	}
	t.Cleanup(func() { companionToolRegistry[name] = original })
}

// toolAnswer returns the tool message the loop wrote for one call.
func toolAnswer(transcript []ChatMsg, callID string) string {
	for _, msg := range transcript {
		if msg.Role == "tool" && msg.ToolCallID == callID {
			return msg.Content
		}
	}
	return ""
}

// TestCompanionLoopServesTheCallsThatFit: a round that asks for more calls
// than the cap allows serves the ones that fit and refuses the rest. Only the
// calls that ran spend the budget of the run.
func TestCompanionLoopServesTheCallsThatFit(t *testing.T) {
	ran := 0
	stubCompanionServerTool(t, "get_city_kit", &ran)
	calls := []ToolCallReq{}
	for i := 0; i <= companionMaxCallsPerRound; i++ {
		calls = append(calls, companionTestCall(fmt.Sprintf("call_%d", i), "get_city_kit", "{}"))
	}
	model := &scriptedModel{responses: []ChatResponse{
		{ToolCalls: calls},
		{Content: "here is what I could verify"},
	}}
	s := newCompanionLoopServer(model)
	state := &companionCheckpoint{}
	save := func(companionCheckpoint) error { return nil }
	park := func(companionCheckpoint) error {
		t.Fatal("a round of server tools must not park on the device")
		return nil
	}

	result, err := s.runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "what did I do", save, park)
	if err != nil {
		t.Fatalf("expected the loop to finish, got %v", err)
	}
	if result.Reply != "here is what I could verify" {
		t.Fatalf("unexpected reply %q", result.Reply)
	}
	if ran != companionMaxCallsPerRound {
		t.Fatalf("the calls that fit must run, got %d of %d", ran, companionMaxCallsPerRound)
	}
	if state.ToolCalls != companionMaxCallsPerRound {
		t.Fatalf("only the calls that ran may spend the budget, got %d", state.ToolCalls)
	}
	if answered := answeredCallIDs(state.Transcript); len(answered) != len(calls) {
		t.Fatalf("every call of the round must be answered, got %d of %d", len(answered), len(calls))
	}
	if refused := toolAnswer(state.Transcript, fmt.Sprintf("call_%d", companionMaxCallsPerRound)); !strings.Contains(refused, "tool_budget_exhausted") {
		t.Fatalf("the call beyond the cap must be refused with the budget error, got %q", refused)
	}
}

// TestCompanionLoopRefusedCallsDoNotSpendTheBudget: a call the loop cannot
// serve runs nothing, so it never spends the budget of the run. The loop
// keeps asking for tools while the budget is left.
func TestCompanionLoopRefusedCallsDoNotSpendTheBudget(t *testing.T) {
	ran := 0
	stubCompanionServerTool(t, "get_city_kit", &ran)
	calls := []ToolCallReq{}
	for i := 0; i <= companionMaxCallsPerRound; i++ {
		calls = append(calls, companionTestCall(fmt.Sprintf("call_%d", i), "made_up_tool", "{}"))
	}
	model := &scriptedModel{responses: []ChatResponse{
		{ToolCalls: calls},
		{Content: "here is what I could verify"},
	}}
	s := newCompanionLoopServer(model)
	state := &companionCheckpoint{}
	save := func(companionCheckpoint) error { return nil }
	park := func(companionCheckpoint) error { return nil }

	if _, err := s.runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "what did I do", save, park); err != nil {
		t.Fatalf("expected the loop to finish, got %v", err)
	}
	if state.ToolCalls != 0 {
		t.Fatalf("a refused call must not spend the budget of the run, got %d", state.ToolCalls)
	}
	if ran != 0 {
		t.Fatalf("a refused call must not run a tool, got %d executions", ran)
	}
	if len(model.requests) != 2 {
		t.Fatalf("the loop must keep asking while the budget is left, got %d rounds", len(model.requests))
	}
}

// TestCompanionLoopStopsAskingWhenTheBudgetIsSpent: the loop stops asking
// for tools once the run budget is spent and answers from the evidence it
// collected.
func TestCompanionLoopStopsAskingWhenTheBudgetIsSpent(t *testing.T) {
	ran := 0
	stubCompanionServerTool(t, "get_city_kit", &ran)
	model := &scriptedModel{responses: []ChatResponse{
		{ToolCalls: []ToolCallReq{
			companionTestCall("call_a", "get_city_kit", "{}"),
			companionTestCall("call_b", "get_city_kit", "{}"),
		}},
		{Content: "here is what I could verify"},
	}}
	s := newCompanionLoopServer(model)
	state := &companionCheckpoint{ToolCalls: companionMaxToolCalls - 1}
	save := func(companionCheckpoint) error { return nil }
	park := func(companionCheckpoint) error { return nil }

	result, err := s.runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "what did I do", save, park)
	if err != nil {
		t.Fatalf("expected the loop to finish, got %v", err)
	}
	if result.Reply != "here is what I could verify" {
		t.Fatalf("unexpected reply %q", result.Reply)
	}
	if ran != 1 {
		t.Fatalf("only the calls the budget allowed must run, got %d", ran)
	}
	if refused := toolAnswer(state.Transcript, "call_b"); !strings.Contains(refused, "tool_budget_exhausted") {
		t.Fatalf("the call beyond the run budget must be refused, got %q", refused)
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

func TestCompanionToolsStayOutOfGeneralRegistry(t *testing.T) {
	for name := range companionToolRegistry {
		if name != "get_traveler_profile" && toolRegistry[name] != nil {
			t.Errorf("companion tool %q is also registered for general dispatch", name)
		}
	}
	if companionToolRegistry["recall_memory"] != nil {
		t.Fatal("private recall must use the authorized device tool")
	}
	if tools := companionOfferedDeviceTools(companionTurnContext{}); len(tools) != 0 {
		t.Fatalf("default turn requested no device tools, got %v", tools)
	}
	recall := companionTurnContext{DeviceTools: []string{"recall_memory", "save_place"}}
	if tools := companionOfferedServerTools(recall); len(tools) != 0 {
		t.Fatalf("private recall also exposed server tools: %v", tools)
	}
	if tools := companionOfferedDeviceTools(recall); len(tools) != 1 || tools[0] != "recall_memory" {
		t.Fatalf("the explicit device recall request was dropped: %v", tools)
	}
}

func TestCompanionHostedTurnCannotUseConnectedAppFootprintTools(t *testing.T) {
	for _, name := range []string{"get_footprint_day", "get_footprint_timeline"} {
		t.Run(name, func(t *testing.T) {
			// Even a stale model request or an untrusted device hint cannot
			// transfer a separate app's authorization to this conversation.
			model := &scriptedModel{responses: []ChatResponse{
				{ToolCalls: []ToolCallReq{companionTestCall("query", name, "{}")}},
				{Content: "Open Footprints to review that day."},
			}}
			srv := newCompanionLoopServer(model)
			state := &companionCheckpoint{Context: companionTurnContext{DeviceTools: []string{name}}}
			save := func(companionCheckpoint) error { return nil }
			park := func(companionCheckpoint) error {
				t.Fatal("a hosted request must not be forwarded to the device")
				return nil
			}
			_, err := srv.runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "What did I do yesterday?", save, park)
			if err != nil {
				t.Fatal(err)
			}
			if len(model.requests) != 2 || state.ToolCalls != 0 ||
				!strings.Contains(toolAnswer(state.Transcript, "query"), "tool_unavailable") {
				t.Fatal("a model call outside the granted tools must not execute")
			}
			tools, err := json.Marshal(model.requests[0].Tools)
			if err != nil || strings.Contains(string(tools), name) ||
				strings.Contains(model.requests[0].Messages[0].Content, name) {
				t.Fatal("the hosted tool list or prompt advertised private footprint access")
			}
			// Older runs may contain tool traces. They must still be kept
			// out of the long-lived conversation archive.
			legacy := companionResult{Trace: []companionTrace{{Name: name, Status: "ok"}}}
			if !legacy.readPrivateRecords() {
				t.Fatal("a legacy footprint reply lost its privacy marker")
			}
		})
	}
}
