package harness

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"
)

func TestV2DeviceNegotiation(t *testing.T) {
	for _, header := range []string{"", "unknown", locationView, "get_current_location, get_current_location", "plan_route,"} {
		var c companionTurnContext
		if c.negotiateDeviceTools(header) {
			t.Fatalf("accepted %q", header)
		}
	}
	c := companionTurnContext{Location: &companionFix{}, UsesCurrentLocation: true}
	if !c.negotiateDeviceTools("get_current_location, get_map_context,recall_memory") || c.CatalogVersion != 2 || c.Location != nil || c.UsesCurrentLocation || len(companionOfferedDeviceTools(c)) != 3 {
		t.Fatal("v2 negotiation failed")
	}
}
func TestV2OriginProjection(t *testing.T) {
	now := time.Date(2026, 1, 1, 12, 0, 0, 0, time.UTC)
	checkpoint := func(purpose string) companionCheckpoint {
		return companionCheckpoint{Context: companionTurnContext{CatalogVersion: 2}, Pending: &companionPendingTool{Name: locationTool, Arguments: json.RawMessage(`{"purpose":"` + purpose + `"}`)}}
	}
	const raw = `{"status":"ok","latitude":35.0116,"longitude":135.7681,"name":"do not forward","expires_at":"2026-01-01T12:01:00Z"}`
	for _, purpose := range []string{"display", "route", "nearby"} {
		state := checkpoint(purpose)
		result := string(state.projectDeviceReceipt(locationTool, json.RawMessage(raw), now))
		if !strings.Contains(result, `"status":"ok"`) || strings.Contains(result, "35.0116") || strings.Contains(result, "135.7681") || strings.Contains(result, "do not forward") {
			t.Errorf("leak in %s receipt", purpose)
		}
		if (purpose == "nearby") != (state.Context.Location != nil && state.Context.UsesCurrentLocation && state.Context.OriginExpiresAt != nil) || state.Context.SearchArea != nil {
			t.Error("wrong origin")
		}
	}
	for _, r := range []string{raw, `{"status":"denied","latitude":35.0116}`, `{"status":"ok","latitude":35.0116,"longitude":135.7681}`} {
		state := checkpoint("nearby")
		v := string(state.projectDeviceReceipt(locationTool, json.RawMessage(r), now.Add(time.Hour)))
		if state.Context.Location != nil || strings.Contains(v, "35.0116") || strings.Contains(v, `"ok"`) {
			t.Fatal("expired, incomplete or denied fix accepted")
		}
	}
	state := checkpoint("nearby")
	manual := json.RawMessage(`{"status":"ok","manual":true,"latitude":35.0116,"longitude":135.7681,"name":"Kyoto"}`)
	if !strings.Contains(string(state.projectDeviceReceipt(locationTool, manual, now)), "selected_area") || state.Context.Location != nil || state.Context.SearchArea == nil {
		t.Fatal("manual area misrepresented")
	}
}
func TestV2DeviceSchemas(t *testing.T) {
	state := companionCheckpoint{Context: companionTurnContext{CatalogVersion: 2}}
	for _, tc := range []struct {
		name, args string
		valid      bool
	}{
		{locationTool, `{"purpose":"display"}`, true}, {locationTool, `{"purpose":"anything"}`, false}, {locationTool, `{"purpose":"nearby","latitude":1}`, false},
		{"filter_visible", `{"category":"coffee","quietness":true}`, true}, {"filter_visible", `{"price_max":6}`, false}, {"filter_visible", `{"silent":true}`, false},
		{"list_saved_places", `{"offset":2.1}`, false}, {"list_map_experiences", `{"offset":8}`, true}, {"get_place_details", `{}`, false},
		{"recall_memory", `{"source":"dialogue","topic":"Kyoto"}`, true}, {"recall_memory", `{"offset":0}`, false},
		{"recall_memory", `{"source":"dialogue","topic":"Kyoto","from":"2026-10-03","to":"2026-10-01"}`, false},
	} {
		if validTravelDeviceArguments(&state, tc.name, json.RawMessage(tc.args), "") != tc.valid {
			t.Errorf("%s %s", tc.name, tc.args)
		}
	}
}

func TestPositionLabelReachesOnlyDisplayTurn(t *testing.T) {
	now := time.Now()
	const raw = `{"status":"ok","location_label":"示例市 · 纸鸢路","approximate":false,"name":"unrelated","latitude":35.0116,"longitude":135.7681}`
	state := companionCheckpoint{
		Context: companionTurnContext{CatalogVersion: 2},
		Pending: &companionPendingTool{CallID: "where", Name: locationTool, Arguments: json.RawMessage(`{"purpose":"display"}`)},
		Trace:   []companionTrace{{Name: locationTool, Status: "waiting"}},
	}
	state.acceptDeviceReceipt(json.RawMessage(raw), now)
	if state.Pending != nil || len(state.Transcript) != 1 || state.Transcript[0].ToolCallID != "where" || !state.Trace[0].LocationAnswered || state.RouteBound || state.Context.Location != nil {
		t.Fatal("display must answer the pending call without binding an origin")
	}
	content := state.Transcript[0].Content
	if !strings.Contains(content, `"location_label":"示例市 · 纸鸢路"`) || strings.Contains(content, "35.0116") || strings.Contains(content, "135.7681") || strings.Contains(content, "unrelated") {
		t.Fatal("wrong display evidence", content)
	}
	for _, tc := range []struct{ purpose, receipt string }{
		{"route", raw}, {"nearby", raw}, {"display", `{"status":"denied","location_label":"street"}`}, {"display", `{"status":"ok","location_label":"street\nunsafe"}`},
	} {
		state.Pending = &companionPendingTool{Name: locationTool, Arguments: json.RawMessage(`{"purpose":"` + tc.purpose + `"}`)}
		if strings.Contains(string(state.projectDeviceReceipt(locationTool, json.RawMessage(tc.receipt), now)), "location_label") {
			t.Fatal("unexpected location label")
		}
	}
	for _, raw := range []string{`{"status":"ok"}`, `{"status":"ok","location_label":"示例市","approximate":true}`} {
		display := string(state.projectDeviceReceipt(locationTool, json.RawMessage(raw), now))
		if !strings.Contains(display, "position_found") || strings.Contains(display, "privately") || strings.Contains(raw, "示例市") && !strings.Contains(display, `"approximate":true`) {
			t.Fatal(display)
		}
	}
	prompt := companionSystemPrompt(state.Context, nil, []string{locationTool})
	if !strings.Contains(prompt, "location_label") || strings.Contains(prompt, "acknowledge the private display") {
		t.Fatal("missing location guidance")
	}
}

func TestLocationAnswerResumesWithStreetAndFollowUpRequestsFreshOrigin(t *testing.T) {
	const question, answer = "我现在在哪里？", "你在示例市的风筝路附近。"
	model := &scriptedModel{responses: []ChatResponse{
		{ToolCalls: []ToolCallReq{companionTestCall("display", locationTool, `{"purpose":"display"}`)}},
		{Content: answer},
		{ToolCalls: []ToolCallReq{companionTestCall("nearby", locationTool, `{"purpose":"nearby"}`)}},
	}}
	s := newCompanionLoopServer(model)
	turn := companionTurnContext{CatalogVersion: 2, DeviceTools: []string{locationTool}}
	state := companionCheckpoint{Context: turn}
	save := func(companionCheckpoint) error { return nil }
	run := func(history []companionMessage, text string) (companionResult, error) {
		return s.runCompanionTurn(context.Background(), Identity{ID: "owner"}, &state, history, text, save, save)
	}
	if _, err := run(nil, question); !errors.Is(err, errCompanionWaiting) || state.Pending == nil || state.Pending.CallID != "display" {
		t.Fatal("missing display request", err)
	}
	state.acceptDeviceReceipt(json.RawMessage(`{"status":"ok","location_label":"示例市 · 风筝路","approximate":false}`), time.Now())
	result, err := run(nil, question)
	if err != nil || result.Reply != answer || len(result.Trace) != 1 || !result.Trace[0].LocationAnswered || result.readPrivateRecords() {
		t.Fatal("display answer cannot be reused", err)
	}
	msgs := model.requests[1].Messages
	if !strings.Contains(msgs[len(msgs)-1].Content, "风筝路") {
		t.Fatal("missing street in resumed model request")
	}
	state = companionCheckpoint{Context: turn}
	history := []companionMessage{{Role: "user", Text: question}, {Role: "assistant", Text: result.Reply}}
	if _, err = run(history, "那附近有什么咖啡馆？"); !errors.Is(err, errCompanionWaiting) || state.Pending == nil || state.Pending.CallID != "nearby" || state.Context.Location != nil {
		t.Fatal("missing fresh origin request", err)
	}
	if model.requests[2].Messages[2].Content != answer {
		t.Fatal("lost location answer in follow-up")
	}
}
