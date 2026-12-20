package harness

import (
	"database/sql"
	"encoding/json"
	"reflect"
	"slices"
	"strings"
	"testing"
)

func TestCompanionDeploymentParity(t *testing.T) {
	const owner = "11a00000-0000-4000-8000-000000000001"
	const other = "11a00000-0000-4000-8000-000000000002"
	cfg := Config{FirstPartyAuth: true, DailyBriefOverpassURL: "https://geo.example.test/api/interpreter",
		TikHubAPIKey: "test-social", TavilyAPIKey: "test-web", GoogleRoutesAPIKey: "test-routes", GoogleRoutesAccount: owner,
		DoubaoAppID: "fixture", DoubaoAccessToken: "test-voice", DoubaoAccount: owner}
	newServer := func(private bool) *Server {
		c := cfg
		c.PrivateServer = private
		s := NewServer(c, nil, nil)
		s.accountAuth = &firstPartyAuth{}
		s.cfg.CompanionRuntime = "dsh_openai"
		s.companionRuns = &companionRunStore{postgres: NewPostgresStore(&sql.DB{}), cipher: newTestHarness(t).srv.crypto}
		return s
	}
	hosted, private := newServer(false), newServer(true)
	a, b := hosted.companionCatalog(owner), private.companionCatalog(owner)
	if !reflect.DeepEqual(a, b) || len(a["server"]) != len(companionToolRegistry) || len(a["device"])+len(a["presentation"]) != len(companionDeviceTools)-1 || slices.Contains(a["presentation"], locationView) {
		t.Fatalf("catalogs diverged: %v and %v", a, b)
	}
	for _, s := range []*Server{hosted, private} {
		if !s.voiceEnabled(owner) || s.voiceEnabled(other) || !s.routesEnabledFor(owner) || slices.Contains(s.companionCatalog(other)["server"], "plan_public_route") {
			t.Fatal("account grant mismatch")
		}
		state := companionTurnContext{MultiStop: true, SelectedTrip: true}
		if !state.negotiateDeviceTools(strings.Join(slices.Concat(a["device"], a["presentation"]), ",")) {
			t.Fatal("published v2 catalog cannot be negotiated")
		}
		if got := len(companionToolSpecs(state, s.companionToolsFor(owner, state))); got != len(companionToolRegistry)+len(companionDeviceTools)-1 {
			t.Fatalf("incomplete catalog: %d", got)
		}
		for _, privateRead := range []bool{false, true} {
			state.PrivateEvidence = privateRead
			state.PrivateRecords = privateRead
			device := companionOfferedDeviceTools(state)
			if privateRead && (slices.Contains(device, locationTool) || slices.Contains(device, areaTool) || slices.Contains(device, "plan_route")) {
				t.Fatal("device egress after private read")
			}
			if companionSystemPrompt(state, s.companionToolsFor(owner, state), device) != companionSystemPrompt(state, hosted.companionToolsFor(owner, state), device) {
				t.Fatal("different system prompts")
			}
			names := s.companionToolsFor(owner, state)
			if privateRead && slices.ContainsFunc(names, publicCompanionLookup) {
				t.Fatal("public lookup after private evidence")
			}
			if !reflect.DeepEqual(companionToolSpecs(state, names), companionToolSpecs(state, hosted.companionToolsFor(owner, state))) {
				t.Fatal("tool schemas differ")
			}
		}
	}
	private.cfg.GoogleRoutesAccount = ""
	if private.routesEnabledFor(owner) {
		t.Fatal("unscoped private routes")
	}
}

func TestNearbyConfigurationMatchesPromptAndCatalog(t *testing.T) {
	for _, url := range []string{"", "http://insecure.test/api/interpreter", "https://user@bad.test/api/interpreter", "https://bad.test/?key=fixture"} {
		s := NewServer(Config{DailyBriefOverpassURL: url}, nil, nil)
		for _, state := range []companionTurnContext{{SearchArea: &companionArea{Name: "Kyoto"}}, {UsesCurrentLocation: true, Location: &companionFix{Latitude: 1, Longitude: 2}}} {
			tools := s.companionToolsFor("owner", state)
			spec, _ := json.Marshal(companionToolSpecs(state, tools))
			if slices.Contains(s.companionCatalog("owner")["server"], "search_places") || strings.Contains(string(spec), "search_places") || strings.Contains(companionSystemPrompt(state, tools, nil), "search_places") {
				t.Fatal("advertised disabled nearby search")
			}
		}
	}
}
