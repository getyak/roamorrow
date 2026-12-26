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

// A scheduled check may look up a place, but only from labels the traveler
// wrote themselves, and only as one fixed question. Nothing else — a device
// suggestion, an observation, a coordinate, a free-text query — may reach the
// search provider.
func TestCheckPlaceStatusReadsOnlyTheTravelersOwnLabels(t *testing.T) {
	f, _ := newCheckFixture(t)
	s := f.h.srv
	// Research is metered per account, so the lookup needs a real account row.
	const account = "cc330000-0000-4000-8000-0000000000ee"
	if _, err := f.db.Exec(`INSERT INTO harness.accounts(id,email,email_verified_at,password_hash)
 VALUES ($1,'place-status@example.invalid',now(),'test-only')`, account); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _, _ = f.db.Exec("DELETE FROM harness.accounts WHERE id=$1", account) })
	s.cfg.TavilyAPIKey = "fixture"
	s.accountAuth = &firstPartyAuth{db: f.db}
	calls := 0
	queries := []string{}
	s.webSearchClient.Transport = travelRoundTrip(func(r *http.Request) (*http.Response, error) {
		calls++
		if r.Method != "POST" || r.URL.Host != "api.tavily.com" || r.Header.Get("Authorization") != "Bearer fixture" {
			t.Error("unexpected provider request")
		}
		body, _ := io.ReadAll(r.Body)
		var payload struct {
			Query string `json:"query"`
		}
		_ = json.Unmarshal(body, &payload)
		queries = append(queries, payload.Query)
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"results":[{"title":"Pier","url":"https://example.org/pier","content":"Open 06:00-21:00"}]}`))}, nil
	})
	at := time.Date(2026, 12, 21, 7, 0, 0, 0, time.UTC)
	e := &toolEnv{s: s, ident: Identity{ID: account}, referenceAt: at, check: &checkRunContext{},
		checkLabels: "在 Kyoto 赶船：去 Pier 之前提醒我动身"}
	run := func(raw string) ToolResult {
		t.Helper()
		result, err := checkPlaceStatusTool.run(context.Background(), e, json.RawMessage(raw))
		if err != nil {
			t.Fatal(err)
		}
		return result
	}

	result := run(`{"city":"Kyoto","place":"Pier","topic":"opening_hours"}`)
	data, _ := result.Data.(map[string]any)
	if result.Status != "ok" || calls != 1 || len(result.Provenance) != 1 || result.Provenance[0] != "https://example.org/pier" {
		t.Fatalf("no verified lookup: %+v", result)
	}
	if queries[0] != "Pier Kyoto opening hours" {
		t.Fatalf("the query is not composed by the server: %q", queries[0])
	}
	if data["retrievedAt"] != "2026-12-21T07:00:00Z" || data["source"] != "public web search" || data["cannotEstablish"] == "" {
		t.Fatalf("the evidence does not state its source, time and limits: %+v", data)
	}

	// Nothing the traveler did not write may become a place.
	for _, bad := range []string{
		`{"city":"Kyoto","place":"Marina","topic":"opening_hours"}`,
		`{"city":"Osaka","place":"Pier","topic":"opening_hours"}`,
	} {
		if got := run(bad); got.Status != "error" || got.Error != "use_original_public_labels" || calls != 1 {
			t.Fatalf("an unapproved label reached the provider: %s -> %+v", bad, got)
		}
	}
	// A coordinate, a one-character fragment, an unknown topic and an unknown
	// field are refused before anything is sent.
	for _, bad := range []string{
		`{"city":"Kyoto","place":"35.01,135.76","topic":"opening_hours"}`,
		`{"city":"Kyoto","place":"P","topic":"opening_hours"}`,
		`{"city":"Kyoto","place":"Pier","topic":"weather"}`,
		`{"city":"Kyoto","place":"Pier","topic":"opening_hours","query":"anything"}`,
	} {
		if got := run(bad); got.Status != "error" || got.Error != "invalid_arguments" || calls != 1 {
			t.Fatalf("a malformed call reached the provider: %s -> %+v", bad, got)
		}
	}

	// The tool exists only inside a wake-up, with the traveler's own words.
	e.check = nil
	if got := run(`{"city":"Kyoto","place":"Pier","topic":"opening_hours"}`); got.Error != "tool_unavailable" || calls != 1 {
		t.Fatalf("a chat turn reached the check tool: %+v", got)
	}
	e.check = &checkRunContext{}
	e.checkLabels = "  "
	if got := run(`{"city":"Kyoto","place":"Pier","topic":"opening_hours"}`); got.Error != "tool_unavailable" || calls != 1 {
		t.Fatalf("a check without the traveler's words reached the provider: %+v", got)
	}
}

// The wake-up only offers the lookup when the traveler allowed the public web
// for this check, and the call is recorded in the trace either way. This
// fixture's owner is not a metered account, so the provider itself is out of
// reach here; the verified answer is covered by the tool test above.
func TestCompanionCheckOffersPlaceStatusOnlyWhenWebIsAuthorized(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	s.cfg.TavilyAPIKey = "fixture"
	s.accountAuth = &firstPartyAuth{db: f.db}
	r.Goal = "在 Kyoto 赶船：去 Pier 之前提醒我动身"
	r.Mode = "daily"
	r.Clock = "18:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	quiet, worker := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet"}`))
	s.cfg.DailyBriefWorkerURL = quiet.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	if body := <-worker.runBody; strings.Contains(body, `"name":"check_place_status"`) {
		t.Fatal("a check that was never allowed the public web was offered the lookup")
	}

	// The traveler allows it, and the call is recorded like any other.
	current, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil {
		t.Fatal(err)
	}
	allowed := current.checkRule
	allowed.Web = true
	var after checkState
	f.check("PUT", "", allowed, 200, &after)

	ts, verified := newScriptedCheckWorker(t,
		toolEvent("call-1", "check_place_status", `{"city":"Kyoto","place":"Pier","topic":"timetable"}`),
		completeEvent(`{"outcome":"quiet"}`),
	)
	s.cfg.DailyBriefWorkerURL = ts.URL
	f.clock = *after.Next
	c2, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.runCheck(ctx, c2); err != nil {
		t.Fatal(err)
	}
	if body := <-verified.runBody; !strings.Contains(body, `"name":"check_place_status"`) {
		t.Fatal("an authorized check was not offered the lookup")
	}
	found := false
	for _, entry := range checkTraceEntries(t, f, c2.Lease) {
		if entry.Name == "check_place_status" {
			found = true
		}
	}
	if !found {
		t.Fatal("the lookup was not recorded in the trace")
	}
}

// A traveler writes place names in their own language, and those names must
// work. A name containing digits cannot be looked up at all: the label rule
// admits letters only, which is what keeps a coordinate pair from being
// assembled out of two labels.
func TestCheckPlaceStatusAcceptsTheTravelersOwnLanguageAndRefusesDigits(t *testing.T) {
	f, _ := newCheckFixture(t)
	s := f.h.srv
	const account = "cc330000-0000-4000-8000-0000000000ef"
	if _, err := f.db.Exec(`INSERT INTO harness.accounts(id,email,email_verified_at,password_hash)
 VALUES ($1,'place-status-cjk@example.invalid',now(),'test-only')`, account); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _, _ = f.db.Exec("DELETE FROM harness.accounts WHERE id=$1", account) })
	s.cfg.TavilyAPIKey = "fixture"
	s.accountAuth = &firstPartyAuth{db: f.db}
	calls := 0
	queries := []string{}
	s.webSearchClient.Transport = travelRoundTrip(func(r *http.Request) (*http.Response, error) {
		calls++
		body, _ := io.ReadAll(r.Body)
		var payload struct {
			Query string `json:"query"`
		}
		_ = json.Unmarshal(body, &payload)
		queries = append(queries, payload.Query)
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"results":[{"title":"码头","url":"https://example.org/pier","content":"06:00-21:00"}]}`))}, nil
	})
	at := time.Date(2026, 12, 21, 7, 0, 0, 0, time.UTC)
	e := &toolEnv{s: s, ident: Identity{ID: account}, referenceAt: at, check: &checkRunContext{},
		checkLabels: "晚上在京都赶船：去码头之前提醒我动身；顺便看看 T2 航站楼"}
	run := func(raw string) ToolResult {
		t.Helper()
		result, err := checkPlaceStatusTool.run(context.Background(), e, json.RawMessage(raw))
		if err != nil {
			t.Fatal(err)
		}
		return result
	}

	result := run(`{"city":"京都","place":"码头","topic":"opening_hours"}`)
	if result.Status != "ok" || calls != 1 || len(result.Provenance) != 1 {
		t.Fatalf("a name in the traveler's own language was refused: %+v", result)
	}
	if queries[0] != "码头 京都 opening hours" {
		t.Fatalf("the query is not composed by the server: %q", queries[0])
	}

	// Even when the traveler wrote it, a name with digits cannot become a
	// label: that is the price of refusing coordinates.
	for _, bad := range []string{
		`{"city":"京都","place":"T2","topic":"opening_hours"}`,
		`{"city":"京都","place":"7-Eleven","topic":"opening_hours"}`,
	} {
		if got := run(bad); got.Status != "error" || got.Error != "invalid_arguments" || calls != 1 {
			t.Fatalf("a name with digits reached the provider: %s -> %+v", bad, got)
		}
	}
}
