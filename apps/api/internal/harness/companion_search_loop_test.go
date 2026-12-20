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

func TestCompanionOverpassScopedFallback(t *testing.T) {
	// A failed node sometimes returns an HTML error page with HTTP 200.
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/failed":
			fmt.Fprint(w, "<html>runtime error</html>")
		case "/empty":
			fmt.Fprint(w, `{"elements":[]}`)
		case "/regional", "/city":
			if !strings.Contains(r.FormValue("data"), "35.011640,135.768029") {
				t.Error("query center changed")
			}
			fmt.Fprint(w, `{"elements":[{"type":"node","id":42,"lat":35.011,"lon":135.768,"tags":{"name":"Fixture Cafe","amenity":"cafe"}}]}`)
		default:
			t.Error("unexpected request")
		}
	}))
	defer server.Close()
	old := http.DefaultTransport
	http.DefaultTransport = server.Client().Transport
	t.Cleanup(func() { http.DefaultTransport = old })
	s := NewServer(Config{DailyBriefOverpassURL: server.URL + "/failed", DailyBriefOverpassFallbackURL: server.URL + "/city", DailyBriefOverpassFallbackDestinations: "Thun",
		CompanionOverpassRegionURL: server.URL + "/regional", CompanionOverpassBounds: "67,0,146,49"}, nil, nil)
	if s.companionFallback(&companionArea{Name: "Thun"}, 46.75, 7.62) != server.URL+"/city" ||
		s.companionFallback(nil, 46.75, 7.62) != "" || s.companionFallback(nil, 35, 135) != server.URL+"/regional" ||
		s.companionFallback(&companionArea{Name: "London"}, 51, -0.1) != "" {
		t.Fatal("incorrect geographic scope")
	}
	state := &companionTurnContext{UsesCurrentLocation: true, Location: &companionFix{Latitude: 35.01164, Longitude: 135.768029}}
	call := func() ToolResult {
		result, err := toolSearchPlaces.run(context.Background(), &toolEnv{s: s, companion: state}, json.RawMessage(`{"categories":["cafe"]}`))
		if err != nil {
			t.Fatal(err)
		}
		return result
	}
	result := call()
	cards := companionCardsFromSearch(result.Data, nil)
	if result.Status != "ok" || cards == nil || cards.PlaceOrigin != "authorized_location" || !strings.Contains(string(cards.Places), "Fixture Cafe") {
		t.Fatal("missing backup card")
	}
	s.cfg.DailyBriefOverpassURL = server.URL + "/empty"
	if result := call(); result.Status != "ok" || result.Data.(map[string]any)["provider"] != "primary" {
		t.Fatal("empty success retried")
	}
	s.cfg.DailyBriefOverpassURL = server.URL + "/failed"
	for _, bad := range []string{"", "67,0,146", "0,0,NaN,45", "-181,0,146,49", "135,35,67,0", "-10,0,50,50"} {
		s.cfg.CompanionOverpassBounds = bad
		if call().Status == "ok" {
			t.Fatal("forwarded an out-of-scope position")
		}
	}
}

func TestCompanionBroadSearchScansOnce(t *testing.T) {
	var filters []string
	for _, name := range companionDefaultPlaceCategories() {
		filters = append(filters, companionPlaceCategoryFilters[name]...)
	}
	for _, selection := range [][]string{filters, companionPlaceCategoryFilters["cafe"]} {
		query := companionOverpassQuery(selection, 1000, 35.01164, 135.768029)
		if strings.Count(query, "(around:") != 1 || !strings.Contains(query, `["name"](around:1000,35.011640,135.768029)`) || !strings.Contains(query, ".hits out tags center qt 60;") {
			t.Fatalf("invalid spatial query: %s", query)
		}
		for _, filter := range selection {
			if !strings.Contains(query, filter) {
				t.Errorf("missing filter: %s", filter)
			}
		}
	}
}

func TestCompanionEarlierSearchMentionsStaySeparateFromLatestCard(t *testing.T) {
	cards := companionCardsFromSearch(map[string]any{"origin_source": "authorized_location", "places": []companionSearchPlace{
		{ID: "osm:way:8", Name: "早茶", Latitude: 31, Longitude: 121, DistanceMeters: 300},
		{ID: "osm:way:9", Name: "未提及", Latitude: 31, Longitude: 121},
	}}, nil)
	cards = companionCardsFromSearch(map[string]any{"origin_source": "selected_area", "places": []companionSearchPlace{
		{ID: "osm:node:8", Name: "公园", Latitude: 32, Longitude: 120},
	}}, cards)
	model := &scriptedModel{responses: []ChatResponse{{Content: "先去 **早茶**，再去 **公园**。"}}}
	s := newCompanionLoopServer(model)
	save := func(companionCheckpoint) error { return nil }
	result, err := s.runCompanionTurn(context.Background(), Identity{ID: "owner"}, &companionCheckpoint{Cards: cards},
		nil, "怎么安排", save, save)
	if err != nil || result.Cards == nil || len(result.Cards.Mentions) != 1 || result.Cards.Mentions[0].ID != "osm:way:8" ||
		result.Cards.PlaceOrigin != "selected_area" || strings.Contains(string(result.Cards.Places), "早茶") {
		t.Fatalf("unexpected map evidence %#v, error %v", result.Cards, err)
	}
}
