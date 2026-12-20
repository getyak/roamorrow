package harness

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"strings"
	"testing"
)

func TestCompanionPublicRoute(t *testing.T) {
	s := NewServer(Config{GoogleRoutesAPIKey: "fixture", GoogleRoutesAccount: "traveler"}, nil, nil)
	e := &toolEnv{s: s, ident: Identity{ID: "traveler"}, currentRequest: "City tour from Station via Garden to Market", companion: &companionTurnContext{}}
	args := json.RawMessage(`{"stops":["Station","Garden","Market"],"city":"City","country":"JP","mode":"walk"}`)
	calls := 0
	payload := `{"routes":[{"legs":[{"distanceMeters":90,"duration":"77s"},{"distanceMeters":2070,"duration":"1500s"}]}]}`
	s.socialClient.Transport = travelRoundTrip(func(r *http.Request) (*http.Response, error) {
		calls++
		body, _ := io.ReadAll(r.Body)
		if r.Method != "POST" || r.URL.Host != "routes.googleapis.com" || r.Header.Get("X-Goog-Api-Key") != "fixture" || strings.Contains(string(body), "City tour") || !strings.Contains(string(body), `"intermediates":[{"address":"Garden, City, JP"}]`) {
			t.Fatal("unexpected public request")
		}
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(payload))}, nil
	})
	dispatch := func(raw json.RawMessage) ToolResult {
		t.Helper()
		result, err := toolPublicRoute.run(context.Background(), e, raw)
		if err != nil {
			t.Fatal(err)
		}
		return result
	}
	result := dispatch(args)
	if result.Status != "ok" || len(result.Provenance) != 1 || !strings.Contains(result.Provenance[0], "waypoints=Garden") {
		t.Fatal("missing navigation source")
	}
	data := result.Data.(map[string]any)
	if data["duration_s"] != float64(1577) || data["distance_m"] != 2160 || len(data["legs"].([]map[string]any)) != 2 {
		t.Fatal("wrong totals")
	}
	payload = `{"routes":[{"legs":[{"distanceMeters":90,"duration":"77s"}]}]}`
	if dispatch(args).Status == "ok" {
		t.Fatal("one leg cannot stand in for two")
	}
	for _, v := range []string{"1.23,4.56", "not present", "secret@example.com"} {
		if dispatch(json.RawMessage(strings.Replace(string(args), "Station", v, 1))).Status == "ok" {
			t.Fatal("unapproved stop")
		}
	}
	e.ident.ID = "another"
	if dispatch(args).Status == "ok" {
		t.Fatal("unscoped credential")
	}
	e.ident.ID = "traveler"
	e.companion.PrivateEvidence = true
	if slices.Contains(s.availableCompanionTools(*e.companion), "plan_public_route") || dispatch(args).Status == "ok" || calls != 2 {
		t.Fatal("public request after private evidence")
	}
}
