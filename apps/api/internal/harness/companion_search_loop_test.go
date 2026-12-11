package harness

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// One real search_places round through the loop, against a fixture Overpass.
// A result that exceeds the per-message limit reaches the model as the nearest
// places plus the full count, while the device card keeps every place.
func TestCompanionLoopShortensAnOversizedSearchForTheModelOnly(t *testing.T) {
	const places = 60
	overpass := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		elements := make([]map[string]any, 0, places)
		for i := 0; i < places; i++ {
			elements = append(elements, map[string]any{
				"type": "node",
				"id":   1000 + i,
				"lat":  31.2235 + float64(i)*0.0002,
				"lon":  121.4455,
				"tags": map[string]string{
					"amenity":         "cafe",
					"name":            fmt.Sprintf("第 %d 家咖啡馆 %s", i, strings.Repeat("静安寺", 12)),
					"addr:full":       strings.Repeat("上海市静安区南京西路", 3),
					"opening_hours":   "Mo-Su 07:30-22:00",
					"cuisine":         "coffee_shop",
					"outdoor_seating": "yes",
				},
			})
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"version": 0.6, "elements": elements})
	}))
	defer overpass.Close()

	// The tool builds its own client, which rides on the default transport.
	original := http.DefaultTransport
	http.DefaultTransport = overpass.Client().Transport
	t.Cleanup(func() { http.DefaultTransport = original })

	model := &scriptedModel{responses: []ChatResponse{
		{ToolCalls: []ToolCallReq{companionTestCall("call_search", "search_places", `{"categories":["cafe"],"radius_meters":1000}`)}},
		{Content: "附近咖啡馆很多"},
	}}
	s := newCompanionLoopServer(model)
	s.cfg.DailyBriefOverpassURL = overpass.URL
	state := &companionCheckpoint{Context: companionTurnContext{
		Locale:     "zh-Hans",
		SearchArea: &companionArea{Name: "上海静安寺", Latitude: 31.2235, Longitude: 121.4455},
	}}
	save := func(companionCheckpoint) error { return nil }
	park := func(companionCheckpoint) error { return errors.New("a server tool must not park") }

	result, err := s.runCompanionTurn(context.Background(), Identity{ID: "owner"}, state, nil, "附近有什么咖啡馆", save, park)
	if err != nil {
		t.Fatalf("the round must finish: %v", err)
	}
	if len(model.requests) != 2 {
		t.Fatalf("expected one tool round and one answer, got %d requests", len(model.requests))
	}
	var answer string
	for _, msg := range model.requests[1].Messages {
		if msg.Role == "tool" && msg.ToolCallID == "call_search" {
			answer = msg.Content
		}
	}
	if answer == "" {
		t.Fatal("the second model request must carry the tool answer")
	}
	if len(answer) > companionToolContentLimit {
		t.Fatalf("the model answer must fit the limit, got %d bytes", len(answer))
	}
	var decoded struct {
		Status string `json:"status"`
		Data   struct {
			Places       []companionSearchPlace `json:"places"`
			PlacesTotal  int                    `json:"places_total"`
			ModelView    string                 `json:"model_view"`
			OriginSource string                 `json:"origin_source"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(answer), &decoded); err != nil {
		t.Fatalf("the tool answer must stay valid JSON: %v", err)
	}
	if decoded.Status != "ok" || decoded.Data.ModelView != "nearest_only" || decoded.Data.PlacesTotal != places {
		t.Fatalf("the model view must report the shortened list: %+v", decoded.Data)
	}
	if decoded.Data.OriginSource != "selected_area" {
		t.Fatalf("the model view must report the bound origin, got %q", decoded.Data.OriginSource)
	}
	if len(decoded.Data.Places) == 0 || len(decoded.Data.Places) >= places {
		t.Fatalf("the model view must be shorter than the full list, got %d", len(decoded.Data.Places))
	}
	if decoded.Data.Places[0].ID != "osm:node:1000" {
		t.Fatalf("the nearest place must survive, got %s", decoded.Data.Places[0].ID)
	}
	if result.Cards == nil || len(result.Cards.Places) == 0 {
		t.Fatal("the device card must carry the places")
	}
	var card []companionSearchPlace
	if err := json.Unmarshal(result.Cards.Places, &card); err != nil {
		t.Fatalf("the card must stay valid JSON: %v", err)
	}
	if len(card) != places {
		t.Fatalf("the device card must keep every place, got %d", len(card))
	}
	if result.Cards.PlaceOrigin != "selected_area" {
		t.Fatalf("the card must report the bound origin, got %q", result.Cards.PlaceOrigin)
	}
	for i := 1; i < len(card); i++ {
		if card[i].DistanceMeters < card[i-1].DistanceMeters {
			t.Fatalf("the card must stay nearest first at %d", i)
		}
	}
}
