package harness

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

// A scheduled check may verify a travel time, but only from labels the
// traveler wrote themselves. Nothing else — a device suggestion, an
// observation, the companion's own earlier wording, a coordinate — may be
// turned into a place the provider is asked about.
func TestCheckTravelTimeReadsOnlyTheTravelersOwnLabels(t *testing.T) {
	s := NewServer(Config{GoogleRoutesAPIKey: "fixture", GoogleRoutesAccount: "traveler"}, nil, nil)
	calls := 0
	payload := `{"routes":[{"legs":[{"distanceMeters":2400,"duration":"1800s"}]}]}`
	s.socialClient.Transport = travelRoundTrip(func(r *http.Request) (*http.Response, error) {
		calls++
		body, _ := io.ReadAll(r.Body)
		if r.Method != "POST" || r.URL.Host != "routes.googleapis.com" || r.Header.Get("X-Goog-Api-Key") != "fixture" ||
			strings.Contains(string(body), "35.01") {
			t.Fatal("unexpected provider request")
		}
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(payload))}, nil
	})
	at := time.Date(2026, 12, 21, 7, 0, 0, 0, time.UTC)
	e := &toolEnv{s: s, ident: Identity{ID: "traveler"}, referenceAt: at, check: &checkRunContext{},
		checkLabels: "在 Kyoto 赶船：从 Hotel 到 Pier 之前提醒我动身"}
	run := func(raw string) ToolResult {
		t.Helper()
		result, err := checkTravelTimeTool.run(context.Background(), e, json.RawMessage(raw))
		if err != nil {
			t.Fatal(err)
		}
		return result
	}
	args := `{"city":"Kyoto","country":"JP","stops":["Hotel","Pier"],"mode":"drive"}`
	result := run(args)
	data, _ := result.Data.(map[string]any)
	if result.Status != "ok" || calls != 1 || len(result.Provenance) != 1 || !strings.Contains(result.Provenance[0], "origin=Hotel") {
		t.Fatalf("no verified travel time: %+v", result)
	}
	if data["duration_s"] != float64(1800) || data["distance_m"] != 2400 || len(data["legs"].([]map[string]any)) != 1 {
		t.Fatalf("wrong totals: %+v", data)
	}
	if data["retrievedAt"] != "2026-12-21T07:00:00Z" {
		t.Fatalf("the estimate is not dated: %+v", data["retrievedAt"])
	}

	// Nothing the traveler did not write may become a place.
	for _, stop := range []string{"Marina", "35.01,135.76", "H"} {
		if got := run(strings.Replace(args, "Pier", stop, 1)); got.Status != "error" || got.Error != "use_original_public_stop_labels" || calls != 1 {
			t.Fatalf("unapproved stop %q reached the provider: %+v", stop, got)
		}
	}
	if got := run(strings.Replace(args, "Kyoto", "Osaka", 1)); got.Error != "invalid_arguments" || calls != 1 {
		t.Fatalf("a city the traveler never named was accepted: %+v", got)
	}
	if got := run(strings.Replace(args, `"JP"`, `"CN"`, 1)); got.Error != "invalid_arguments" || calls != 1 {
		t.Fatalf("mainland China is not served by this provider: %+v", got)
	}
	if got := run(strings.Replace(args, `"drive"`, `"transit"`, 1)); got.Error != "invalid_arguments" || calls != 1 {
		t.Fatalf("an unsupported mode was accepted: %+v", got)
	}

	// The tool exists only inside a wake-up, with labels, for this account.
	e.check = nil
	if got := run(args); got.Error != "tool_unavailable" {
		t.Fatalf("a chat turn reached the check tool: %+v", got)
	}
	e.check = &checkRunContext{}
	e.checkLabels = "  "
	if got := run(args); got.Error != "tool_unavailable" {
		t.Fatalf("a check without the traveler's words reached the provider: %+v", got)
	}
	e.checkLabels = "在 Kyoto 赶船：从 Hotel 到 Pier 之前提醒我动身"
	e.ident.ID = "another"
	if got := run(args); got.Error != "tool_unavailable" || calls != 1 {
		t.Fatalf("another account used the credential: %+v", got)
	}
}

// The wake-up only offers the tool when the traveler authorized route reads,
// and a verified duration is recorded in the trace like any other tool call.
func TestCompanionCheckVerifiesTravelTimeOnlyWhenRoutesAreAuthorized(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	s.cfg.GoogleRoutesAPIKey = "fixture"
	s.cfg.GoogleRoutesAccount = f.owner
	calls := 0
	payload := `{"routes":[{"legs":[{"distanceMeters":2400,"duration":"1800s"}]}]}`
	s.socialClient.Transport = travelRoundTrip(func(*http.Request) (*http.Response, error) {
		calls++
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(payload))}, nil
	})

	r.Goal = "在 Kyoto 赶船：从 Hotel 到 Pier 之前提醒我动身"
	r.Routes = true
	r.TravelTime = true
	var v checkState
	f.check("PUT", "", r, 200, &v)
	ts, worker := newScriptedCheckWorker(t,
		toolEvent("call-1", "check_travel_time", `{"city":"Kyoto","country":"JP","stops":["Hotel","Pier"],"mode":"drive"}`),
		completeEvent(`{"outcome":"notify","message":"去码头现在要 30 分钟，最迟 16:40 出发。"}`),
	)
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != r.ID {
		t.Fatalf("claim %v", err)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	if body := <-worker.runBody; !strings.Contains(body, `"name":"check_travel_time"`) {
		t.Fatalf("an authorized check was not offered the tool: %s", body)
	}
	if calls != 1 {
		t.Fatalf("provider calls %d", calls)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 1 || !strings.Contains(feed.Messages[0].Text, "16:40") {
		t.Fatalf("the verified departure did not reach the traveler: %+v", feed.Messages)
	}
	var trace []byte
	if err = f.db.QueryRow(`SELECT trace_enc FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, c.Lease).Scan(&trace); err != nil || len(trace) == 0 {
		t.Fatalf("no tool trace stored: %v", err)
	}
	plain, err := s.crypto.Open(TokenAAD(f.owner, "check-trace/"+c.Lease), trace)
	if err != nil {
		t.Fatal(err)
	}
	var entries []checkTraceEntry
	if err = json.Unmarshal(plain, &entries); err != nil {
		t.Fatal(err)
	}
	verified := false
	for _, entry := range entries {
		if entry.Name == "check_travel_time" && entry.Status == "ok" {
			verified = true
		}
	}
	if !verified {
		t.Fatalf("the trace does not show the verified travel time: %+v", entries)
	}

	// Without route authorization the same goal gets no tool at all, so it
	// cannot state a duration it never checked.
	plainCheck := r
	plainCheck.ID = checkSiblingID
	plainCheck.Routes = true // Legacy saved-route access must not authorize a provider call.
	plainCheck.TravelTime = false
	at := f.clock.Add(30 * time.Minute)
	plainCheck.At = &at
	var pv checkState
	f.check("PUT", "", plainCheck, 200, &pv)
	ts2, worker2 := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet"}`))
	s.cfg.DailyBriefWorkerURL = ts2.URL
	f.clock = *pv.Next
	c2, err := s.claimCheck(ctx)
	if err != nil || c2.Item.ID != plainCheck.ID {
		t.Fatalf("claim %v", err)
	}
	if err = s.runCheck(ctx, c2); err != nil {
		t.Fatal(err)
	}
	if body := <-worker2.runBody; strings.Contains(body, `"name":"check_travel_time"`) || calls != 1 {
		t.Fatalf("an unauthorized check could verify a travel time: %s", body)
	}
}
