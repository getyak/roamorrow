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

func newCompanionLoopServer(model AgentModel) *Server {
	return &Server{agentModel: model, now: func() time.Time { return time.Unix(0, 0).UTC() }}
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

// Exercise the former limits of four rounds, five calls per round and twelve per run.
func TestCompanionLoopLongResearch(t *testing.T) {
	ran := 0
	stubCompanionServerTool(t, "get_city_kit", &ran)
	model := &scriptedModel{}
	for round := 0; round < 6; round++ {
		var calls []ToolCallReq
		for i := 0; i < 6; i++ {
			calls = append(calls, companionTestCall(fmt.Sprintf("call_%d_%d", round, i), "get_city_kit", "{}"))
		}
		model.responses = append(model.responses, ChatResponse{ToolCalls: calls})
	}
	model.responses = append(model.responses, ChatResponse{Content: "done"})
	s := newCompanionLoopServer(model)
	s.cfg.TavilyAPIKey = "fixture"
	s.accountAuth = &firstPartyAuth{}
	state := &companionCheckpoint{}
	save := func(companionCheckpoint) error { return nil }
	result, err := s.runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "compare", save, save)
	if err != nil || result.Reply != "done" || ran != 36 || state.ToolCalls != 36 || len(answeredCallIDs(state.Transcript)) != 36 || state.Rounds != 7 {
		t.Fatalf("incomplete long run: %v calls=%d rounds=%d", err, ran, state.Rounds)
	}
}

func TestCompanionLoopRefusedCallsAreNotCounted(t *testing.T) {
	ran := 0
	stubCompanionServerTool(t, "get_city_kit", &ran)
	calls := []ToolCallReq{}
	for i := 0; i <= 6; i++ {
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

func TestAgentSelectsLocalPresentations(t *testing.T) {
	for _, tc := range []struct {
		name, arguments string
		ok              bool
	}{
		{journalView, `{"view":"overview"}`, true},
		{journalView, `{"view":"day","date":"2026-02-30"}`, false},
		{journalView, `{"view":"day","date":"yesterday"}`, true},
		{journalView, `{"view":"recent","days":7}`, true},
		{journalView, `{"view":"overview","coordinates":[1,2]}`, false},
		{calendarView, `{}`, true},
		{calendarView, `{"send":true}`, false},
		{briefView, `{"time":"24:00"}`, false},
		{briefView, `{"time":"09:00","zone":"Invalid"}`, false},
		{briefView, `{"time":"08:30","include_footprints":true}`, true},
	} {
		t.Run(tc.name+tc.arguments, func(t *testing.T) {
			model := &scriptedModel{responses: []ChatResponse{
				{ToolCalls: []ToolCallReq{companionTestCall("a", tc.name, tc.arguments), companionTestCall("b", tc.name, tc.arguments)}},
				{Content: "See the device."},
			}}
			srv := newCompanionLoopServer(model)
			state := &companionCheckpoint{Context: companionTurnContext{DeviceTools: []string{journalView, briefView, calendarView}}}
			save := func(companionCheckpoint) error { return nil }
			result, err := srv.runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "您能看到我的轨迹吗？", save, save)
			if err != nil || len(result.Trace) != 2 || result.Trace[1].Status != "error" || (result.Trace[0].Status == "scheduled") != tc.ok {
				t.Fatalf("trace: %+v err: %v", result.Trace, err)
			}
			if tc.ok && (string(result.Trace[0].Presentation) != tc.arguments || !strings.Contains(toolAnswer(state.Transcript, "a"), "private_data_returned")) {
				t.Fatal("presentation or privacy receipt missing")
			}
			if tc.name == journalView && !result.readPrivateRecords() {
				t.Fatal("journal trace persisted as public")
			}
		})
	}
}

func TestCompanionCatalogNarrowsOnlyAfterPrivateRead(t *testing.T) {
	state := companionCheckpoint{Context: companionTurnContext{DeviceTools: []string{"plan_route", "recall_memory", "manage_follow_up"}}, Trace: []companionTrace{{Name: "recall_memory", Status: "waiting"}}}
	state.Context.enablePresentations()
	if len(companionOfferedServerTools(state.Context)) == 0 || len(companionOfferedDeviceTools(state.Context)) != 8 {
		t.Fatal("unified catalog was prefiltered")
	}
	state.recordDeviceReceipt("recall_memory", json.RawMessage(`{"status":"ok"}`))
	if len(companionOfferedServerTools(state.Context)) != 0 || len(companionOfferedDeviceTools(state.Context)) != 1 || state.Trace[0].Status != "ok" {
		t.Fatal("a private result retained external tools or lost the receipt")
	}
}

func TestCompanionJournalHandoffSkipsRedundantModelTurn(t *testing.T) {
	model := &scriptedModel{responses: []ChatResponse{{ToolCalls: []ToolCallReq{
		companionTestCall("a", journalView, `{"view":"recent","days":7,"language":"zh-Hans","metric":"walking_distance"}`),
	}}}}
	srv := newCompanionLoopServer(model)
	state := &companionCheckpoint{Context: companionTurnContext{Locale: "en", DeviceTools: []string{journalView}}}
	var saved companionCheckpoint
	save := func(next companionCheckpoint) error { saved = next; return nil }
	result, err := srv.runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "这周走了几公里？", save, save)
	if err != nil || len(model.requests) != 1 || len(result.Trace) != 1 || result.Trace[0].Status != "scheduled" || result.Reply == "" {
		t.Fatalf("expected a single private handoff, got %+v %v", result, err)
	}
	if saved.ToolCalls != 1 || len(saved.Trace) != 1 {
		t.Fatal("missing persisted journal handoff")
	}
	replayed, err := srv.runCompanionTurn(context.Background(), Identity{ID: "owner"}, &saved, nil, "", save, save)
	if err != nil || replayed.Reply != result.Reply || len(model.requests) != 1 {
		t.Fatal("resuming a scheduled journal called the provider again")
	}
	encoded, _ := json.Marshal(model.requests[0])
	if strings.Contains(string(encoded), "web_search") {
		t.Fatal("advertised an unconfigured search provider")
	}
	if validPresentation(journalView, json.RawMessage(`{"view":"overview","language":"other"}`)) {
		t.Fatal("unrecognized locale")
	}
}

func TestJournalHandoffRepairsOmissionsAndReportsRejectedCalls(t *testing.T) {
	for _, raw := range []string{
		`{"view":"recent","days":0}`, `{"view":"recent","days":100}`,
		`{"view":"recent","date":"today"}`, `{"view":"overview","days":3}`,
		`{"view":"recent","coordinates":[1,2]}`, `{"view":"day"}`,
	} {
		if validPresentation(journalView, json.RawMessage(raw)) {
			t.Fatalf("accepted %s", raw)
		}
	}
	model := &scriptedModel{responses: []ChatResponse{
		{ToolCalls: []ToolCallReq{companionTestCall("bad", journalView, `{"view":"recent","days":-1}`)}},
		{ToolCalls: []ToolCallReq{companionTestCall("ok", journalView, `{"view":"recent","language":"zh-CN"}`)}},
		{Content: "See your stops locally."},
	}}
	state := &companionCheckpoint{Context: companionTurnContext{CatalogVersion: 2, DeviceTools: []string{journalView}}}
	save := func(companionCheckpoint) error { return nil }
	result, err := newCompanionLoopServer(model).runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "你能看到我最近去了哪里吗", save, save)
	if err != nil || len(result.Trace) != 2 || result.Trace[0].Status != "error" || result.Trace[1].Status != "scheduled" {
		t.Fatalf("journal handoff: %+v %v", result.Trace, err)
	}
	if receipt := toolAnswer(state.Transcript, "bad"); !strings.Contains(receipt, "invalid_journal_arguments") || !strings.Contains(receipt, `"executed":false`) {
		t.Fatal("rejected call misrepresented as a device failure")
	}
	if got := string(result.Trace[1].Presentation); got != `{"days":7,"language":"zh-Hans","view":"recent"}` {
		t.Fatal(got)
	}
}

func TestDeviceDiningRequiresNearbyOriginAndTypedScope(t *testing.T) {
	state := &companionCheckpoint{Context: companionTurnContext{CatalogVersion: 2, DeviceTools: []string{diningTool, locationTool}}}
	for raw, valid := range map[string]bool{`{}`: true, `{"radius_meters":500,"offset":12}`: true, `{"latitude":1}`: false, `{"offset":-2}`: false, `{"radius_meters":5}`: false} {
		if validTravelDeviceArguments(state, diningTool, json.RawMessage(raw), "") != valid {
			t.Fatal(raw)
		}
	}
	model := &scriptedModel{responses: []ChatResponse{
		{ToolCalls: []ToolCallReq{companionTestCall("d", diningTool, `{}`)}},
		{Content: "Unbound."},
	}}
	save := func(companionCheckpoint) error { return nil }
	result, err := newCompanionLoopServer(model).runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "附近吃喝", save, save)
	if err != nil || len(result.Trace) != 1 || !strings.Contains(toolAnswer(state.Transcript, "d"), "requires_authorized_nearby_origin") {
		t.Fatalf("unbound device search: %+v %v", result.Trace, err)
	}
	for _, ctx := range []companionTurnContext{
		{CatalogVersion: 2, DeviceTools: []string{diningTool}},
		{CatalogVersion: 2, DeviceTools: []string{locationTool, diningTool}, PrivateEvidence: true},
		{DeviceTools: []string{locationTool, diningTool}},
	} {
		for _, name := range companionOfferedDeviceTools(ctx) {
			if name == diningTool {
				t.Fatal("advertised unauthorized search")
			}
		}
	}
}

// Keep the existing boolean fixture assertions against the production entry point.
func validTravelDeviceArguments(state *companionCheckpoint, name string, raw json.RawMessage, user string) bool {
	_, problem := state.prepareArguments(name, raw, user)
	return problem == nil
}

func validPresentation(name string, raw json.RawMessage) bool {
	return validTravelDeviceArguments(&companionCheckpoint{}, name, raw, "")
}

func TestCompanionPromptKeepsMapNamesInline(t *testing.T) {
	for _, tools := range [][]string{nil, {diningTool}} {
		prompt := companionSystemPrompt(companionTurnContext{}, nil, tools)
		for _, phrase := range []string{"**Place Name**", "including the branch", "never invent map links"} {
			if !strings.Contains(prompt, phrase) {
				t.Errorf("missing place guidance %q", phrase)
			}
		}
	}
}
