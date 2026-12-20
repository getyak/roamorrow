package harness

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"
)

func TestCompanionArgumentsCoverAdvertisedCatalog(t *testing.T) {
	state := companionCheckpoint{Context: companionTurnContext{CatalogVersion: 2, MultiStop: true}}
	valid := map[string]string{
		"search_places":        `{"categories":["cafe"],"radius_meters":1200}`,
		"web_search":           `{"query":"Kyoto gardens"}`,
		"search_travel_posts":  `{"destination":"Kyoto","platforms":["x"]}`,
		"plan_public_route":    `{"city":"Kyoto","country":"JP","stops":["Station","Garden"],"mode":"walk"}`,
		"get_city_kit":         `{"city":"Kyoto"}`,
		"find_local_events":    `{"city":"Kyoto","from":"2027-02-01","to":"2027-02-03"}`,
		"list_schedules":       `{}`,
		"manage_check":         `{"id":"12345678-1234-1234-1234-123456789012","action":"resolve","revision":1,"reason":"已经拿了"}`,
		"get_recent_routes":    `{"since":"2026-12-14T00:00:00Z","limit":3}`,
		"get_traveler_profile": `{}`,
		"plan_route":           `{"country":"JP","waypoints":["Cafe"],"destination":"Garden","mode":"walk"}`,
		"list_map_experiences": `{}`, "list_saved_places": `{"offset":2}`,
		"filter_visible":    `{"category":"food","quietness":true}`,
		"get_place_details": `{"place_id":"test-id"}`, "present_place": `{"place_id":"test-id"}`, "save_place": `{"place_id":"test-id"}`,
		"manage_follow_up":     `{"action":"update","id":"12345678-1234-1234-1234-123456789012","dueAt":null}`,
		"recall_memory":        `{"source":"dialogue","topic":"Kyoto"}`,
		"check_visit_history":  `{"places":["Garden"]}`,
		"get_recording_status": `{}`, "get_travel_preferences": `{}`,
		locationTool: `{"purpose":"nearby"}`, diningTool: `{"offset":0}`, mapTool: `{}`, areaTool: `{"name":"Kyoto"}`,
		tripPace: `{}`, tripRead: `{"offset":0}`,
		tripDraft:   `{"title":"A","summary":"Visit","days":[{"date":"2027-01-01","city":"Kyoto","timezone":"Asia/Tokyo","stops":[{"title":"Garden","time":"09:20","minutes":45,"kind":"visit"}]}]}`,
		tripEdit:    `{"revision":"fixture","summary":"Change","changes":[{"action":"update","id":"A","minutes":60}]}`,
		journalView: `{"view":"recent","language":"zh-Hans","days":7}`,
		checkView:   `{}`,
		briefView:   `{"time":"12:12","zone":"Asia/Singapore"}`,
		memoryView:  `{"action":"set_dining_budget","amount":80}`, researchView: `{}`, calendarView: `{}`,
	}
	check := func(name string) {
		t.Helper()
		raw, ok := valid[name]
		if !ok {
			t.Errorf("no valid fixture for %s", name)
			return
		}
		if out, err := state.prepareArguments(name, json.RawMessage(raw), "Garden"); err != nil || string(out) != raw {
			t.Errorf("rejected or changed %s: %+v", name, err)
		}
		if _, err := state.prepareArguments(name, json.RawMessage(`{"untrusted-field":true}`), "Garden"); err == nil {
			t.Errorf("accepted unexpected key in %s", name)
		}
	}
	for name := range companionToolRegistry {
		check(name)
	}
	for name := range companionDeviceTools {
		if name != locationView {
			check(name)
		}
	}
}

func TestCompanionArgumentPathsAndPrivacy(t *testing.T) {
	state := companionCheckpoint{Context: companionTurnContext{CatalogVersion: 2, MultiStop: true}}
	for _, tc := range []struct{ name, raw, field, rule string }{
		{journalView, `{"view":"day","date":"2026-02-30"}`, "$.date", "date"},
		{journalView, `{"view":"recent","days":"untrusted-value"}`, "$.days", "type"},
		{journalView, `{"view":"recent","days":0}`, "$.days", "minimum"},
		{journalView, `{"view":"recent","date":"today"}`, "$.date", "conflict"},
		{journalView, `{"view":"recent","untrusted-key":"untrusted-value"}`, "$", "additionalProperties"},
		{journalView, `{"view":"recent"}{}`, "$", "object"},
		{locationTool, `{"purpose":"untrusted-value"}`, "$.purpose", "enum"},
		{"search_places", `{"categories":["untrusted-value"]}`, "$.categories[0]", "enum"},
		{"search_places", `{"radius_meters":10000}`, "$.radius_meters", "maximum"},
		{"search_travel_posts", `{"destination":"Kyoto","platforms":["x","x"]}`, "$.platforms[1]", "uniqueItems"},
		{"plan_route", `{"destination":"Garden","waypoints":["Cafe",3]}`, "$.waypoints[1]", "type"},
		{tripDraft, `{"title":"A","summary":"S","days":[{"date":"2027-01-01","city":"K","timezone":"Asia/Tokyo","stops":[{"title":"B","time":"09:00"}]}]}`, "$.days[0].stops[0].minutes", "required"},
		{"manage_follow_up", `{"action":"create","title":"untrusted-value","id":"12345678-1234-1234-1234-123456789012"}`, "$.id", "conflict"},
		{"manage_follow_up", `{"action":"complete"}`, "$.id", "required"},
		{"check_visit_history", `{"places":["untrusted-value"]}`, "$.places[0]", "evidence"},
		{"find_local_events", `{"city":"Kyoto","to":"2027-02-30"}`, "$.to", "date"},
		{memoryView, `{"action":"set_dining_budget"}`, "$.amount", "required"},
	} {
		_, p := state.prepareArguments(tc.name, json.RawMessage(tc.raw), "Garden")
		if p == nil || p.Field != tc.field || p.Rule != tc.rule {
			t.Errorf("%s: %+v", tc.name, p)
			continue
		}
		state.rejectArguments(companionTestCall("a", tc.name, tc.raw), p)
	}
	data, _ := json.Marshal(state)
	if strings.Contains(string(data), "untrusted-") || state.ToolCalls != 0 || state.Pending != nil {
		t.Fatal("rejected values escaped or a tool executed")
	}
	if got, p := state.prepareArguments(journalView, json.RawMessage(`{"view":"recent","days":"3","language":"zh-CN"}`), ""); p != nil || !strings.Contains(string(got), `"days":3`) || !strings.Contains(string(got), `"language":"zh-Hans"`) {
		t.Fatal("lost explicit range")
	}
}

func TestCompanionCorrectsDeviceAndServerWithoutReplay(t *testing.T) {
	for _, tc := range []struct{ name, bad, good string }{
		{"plan_route", `{"destination":"Garden","mode":"untrusted-mode"}`, `{"destination":"Garden","mode":"walk"}`},
		{diningTool, `{"radius_meters":-3}`, `{"radius_meters":500}`},
		{tripEdit, `{"revision":"v1","summary":"fix","changes":[{"action":"untrusted-op"}]}`, `{"revision":"v1","summary":"fix","changes":[{"action":"remove","id":"stop"}]}`},
		{"save_place", `{"place_id":true}`, `{"place_id":"test"}`},
		{"web_search", `{"query":true}`, `{"query":"Garden"}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			model := &scriptedModel{responses: []ChatResponse{
				{ToolCalls: []ToolCallReq{companionTestCall("bad", tc.name, tc.bad)}},
				{ToolCalls: []ToolCallReq{companionTestCall("corrected", tc.name, tc.good)}},
				{Content: "Finished."},
			}}
			srv := newCompanionLoopServer(model)
			state := &companionCheckpoint{Context: companionTurnContext{CatalogVersion: 2, DeviceTools: []string{tc.name, locationTool}, UsesCurrentLocation: true, Location: &companionFix{Latitude: 35, Longitude: 135}}}
			ran := 0
			if tc.name == "web_search" {
				original := companionToolRegistry[tc.name]
				stubCompanionServerTool(t, tc.name, &ran)
				companionToolRegistry[tc.name].inputSchema = original.inputSchema
				srv.cfg.TavilyAPIKey = "test"
				srv.accountAuth = &firstPartyAuth{}
			}
			save := func(companionCheckpoint) error { return nil }
			execute := func() (companionResult, error) {
				return srv.runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "Garden", save, save)
			}
			result, err := execute()
			if tc.name == "web_search" {
				if ran != 1 {
					t.Fatalf("server executions %d, %v", ran, err)
				}
			} else {
				if !errors.Is(err, errCompanionWaiting) || state.Pending == nil || state.Pending.CallID != "corrected" || string(state.Pending.Arguments) != tc.good {
					t.Fatalf("pending: %+v %v", state.Pending, err)
				}
				encoded, _ := json.Marshal(state)
				state = &companionCheckpoint{}
				if err := json.Unmarshal(encoded, state); err != nil {
					t.Fatal(err)
				}
				state.acceptDeviceReceipt(json.RawMessage(`{"status":"ok"}`), time.Now())
				result, err = execute()
			}
			if err != nil || result.Reply != "Finished." || len(result.Trace) != 2 || result.Trace[0].Validation == nil || result.Trace[1].Status != "ok" || state.ToolCalls != 1 {
				t.Fatalf("trace: %+v err: %v count %d", result.Trace, err, state.ToolCalls)
			}
			if !strings.Contains(toolAnswer(state.Transcript, "bad"), `"executed":false`) {
				t.Fatal("missing non-execution receipt")
			}
		})
	}
}
