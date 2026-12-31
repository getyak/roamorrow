package harness

import (
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
)

func TestFootprintOAuthOriginAndRedirects(t *testing.T) {
	for _, raw := range []string{"http://example.test", "https://user@mcp.example.test", "https://a.test/foo",
		"https://a.test?resource=other", "https://a.test#fragment", "https://a.test\"",
		"https://-a.test", "https://a.test.", "https://a.test:0", "https://a.test:", "https://a.test:70000", "https://[a.test]"} {
		if origin := footprintOAuthOrigin(raw); origin != "" {
			t.Errorf("accepted noncanonical or insecure origin %q", raw)
		}
	}
	if got := footprintOAuthOrigin("https://MCP.EXAMPLE.TEST/"); got != "https://mcp.example.test" {
		t.Fatalf("canonical origin = %q", got)
	}
	for _, raw := range []string{"https://example.test/callback", "http://localhost.evil.test/callback",
		"http://evil@localhost/callback", "http://127.0.0.1:70000/callback", "http://127.0.0.1:1111/callback?",
		"http://127.0.0.1:1111/callback/%61", "http://127.0.0.1:1111/other", "http://[::1]:1111/callback#result"} {
		if _, valid := footprintOAuthRedirect(raw, false); valid {
			t.Errorf("accepted untrusted redirect %q", raw)
		}
	}
	reg := []string{"http://127.0.0.1/callback/session-a"}
	if !footprintRedirectRegistered(reg, "http://localhost:2345/callback/session-a") ||
		footprintRedirectRegistered(reg, "http://localhost:2345/callback/session-b") ||
		footprintRedirectRegistered(reg, "http://localhost/callback/session-a") {
		t.Fatal("redirect binding must allow a loopback port to vary, not the callback path")
	}
}

func TestFootprintOAuthDiscoveryDisabledWithoutCanonicalOrigin(t *testing.T) {
	s := NewServer(Config{}, nil, nil)
	r := gin.New()
	s.Register(r)
	discovery := httptest.NewRecorder()
	r.ServeHTTP(discovery, httptest.NewRequest(http.MethodGet, footprintProtectedPath, nil))
	if discovery.Code != http.StatusNotFound {
		t.Fatalf("unconfigured publication returned %d", discovery.Code)
	}
	challenge := httptest.NewRecorder()
	r.ServeHTTP(challenge, httptest.NewRequest(http.MethodPost, footprintMCPPath, nil))
	if challenge.Code != http.StatusUnauthorized || strings.Contains(challenge.Header().Get("WWW-Authenticate"), "resource_metadata") {
		t.Fatalf("unconfigured footprints returned %d / %q", challenge.Code, challenge.Header().Get("WWW-Authenticate"))
	}
}

func TestFootprintOAuthLiveChain(t *testing.T) {
	dsn := os.Getenv("FOOTPRINTS_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("requires the dedicated footprint PostgreSQL test database with migrations applied")
	}
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal("cannot open footprint test database")
	}
	t.Cleanup(func() { _ = db.Close() })
	const owner = "8b0fe228-f7e8-4c83-bc7e-b4b7bd721ac4"
	const alternate = "2aacc653-e30e-4db3-8b65-ac6db2951a22"
	const email = "traveler@example.test"
	const issuer = "https://roamorrow.example.test"
	const resource = issuer + footprintMCPPath
	const callback = "http://localhost:2345/callback/roamorrow-test"
	stub := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		var body map[string]any
		switch r.URL.Path {
		case "/auth/v1/otp":
			if json.NewDecoder(r.Body).Decode(&body) != nil || body["email"] != email || body["create_user"] != false {
				t.Error("unexpected code request")
			}
			fmt.Fprint(w, "{}")
		case "/auth/v1/verify":
			if json.NewDecoder(r.Body).Decode(&body) != nil || body["email"] != email || body["token"] != "123456" || body["type"] != "email" {
				t.Error("unexpected verification request")
			}
			fmt.Fprint(w, `{"access_token":"account-owner"}`)
		case "/auth/v1/user":
			var id string
			switch r.Header.Get("Authorization") {
			case "Bearer account-owner":
				id = owner
			case "Bearer account-alternate":
				id = alternate
			default:
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			fmt.Fprintf(w, `{"id":%q,"email":%q,"email_confirmed_at":"2020-01-01T00:00:00Z","identities":[{"provider":"email"}]}`, id, email)
		default:
			t.Error("unexpected identity provider route")
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(stub.Close)
	s := NewServer(Config{FootprintOAuthOrigin: issuer, SupabaseURL: stub.URL, SupabaseAnonKey: "example-project-key"}, NewPostgresStore(db), db)
	now := time.Now().UTC()
	s.now = func() time.Time { return now }
	r := gin.New()
	s.Register(r)
	request := func(method, route, body, contentType, bearer string, cookies ...*http.Cookie) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequest(method, issuer+route, strings.NewReader(body))
		req.Header.Set("Content-Type", contentType)
		req.Header.Set("Accept", "application/json, text/event-stream")
		if bearer != "" {
			req.Header.Set("Authorization", "Bearer "+bearer)
		}
		for _, cookie := range cookies {
			req.AddCookie(cookie)
		}
		rec := httptest.NewRecorder()
		r.ServeHTTP(rec, req)
		return rec
	}
	status := func(w *httptest.ResponseRecorder, want int) *httptest.ResponseRecorder {
		t.Helper()
		if w.Code != want {
			t.Fatalf("response status = %d, want %d", w.Code, want)
		}
		return w
	}
	jsonMap := func(w *httptest.ResponseRecorder) map[string]any {
		t.Helper()
		var result map[string]any
		if json.Unmarshal(w.Body.Bytes(), &result) != nil {
			t.Fatal("response was not a JSON object")
		}
		return result
	}
	mcp := func(bearer, requestBody string, want int) *httptest.ResponseRecorder {
		t.Helper()
		return status(request("POST", footprintMCPPath, requestBody, "application/json", bearer), want)
	}
	const ping = `{"jsonrpc":"2.0","id":1,"method":"ping"}`
	challenge := mcp("", ping, 401)
	if !strings.Contains(challenge.Header().Get("WWW-Authenticate"), issuer+footprintProtectedPath) {
		t.Fatal("missing resource metadata in authentication challenge")
	}
	metadata := jsonMap(status(request("GET", footprintProtectedPath, "", "", ""), 200))
	if metadata["resource"] != resource {
		t.Fatal("discovery advertised wrong resource")
	}
	issuerMetadata := jsonMap(status(request("GET", "/.well-known/oauth-authorization-server", "", "", ""), 200))
	if issuerMetadata["issuer"] != issuer || issuerMetadata["token_endpoint"] != issuer+footprintOAuthPath+"/token" {
		t.Fatal("discovery advertised wrong issuer")
	}
	status(request("POST", footprintOAuthPath+"/register", `{"redirect_uris":["https://untrusted.example.test/callback"]}`, "application/json", ""), 400)
	reg := jsonMap(status(request("POST", footprintOAuthPath+"/register",
		`{"redirect_uris":["http://127.0.0.1/callback/roamorrow-test"],"token_endpoint_auth_method":"none"}`, "application/json", ""), 201))
	clientID, ok := reg["client_id"].(string)
	if !ok || clientID == "" {
		t.Fatal("missing dynamically registered public client identity")
	}
	t.Cleanup(func() {
		_, _ = db.Exec(`DELETE FROM harness.footprint_oauth_sessions WHERE user_id=$1`, owner)
		_, _ = db.Exec(`DELETE FROM harness.footprint_oauth_attempts WHERE client_id=$1`, clientID)
		_, _ = db.Exec(`DELETE FROM harness.footprint_oauth_clients WHERE id=$1`, clientID)
	})

	verifier := footprintOAuthSecret("")
	authQuery := url.Values{
		"client_id": {clientID}, "response_type": {"code"}, "redirect_uri": {callback},
		"state": {"/oauth-test"}, "scope": {footprintOAuthScope}, "resource": {resource},
		"code_challenge_method": {"S256"}, "code_challenge": {base64.RawURLEncoding.EncodeToString(footprintOAuthDigest(verifier))},
	}
	start := func() (string, *http.Cookie) {
		t.Helper()
		rec := status(request("GET", footprintOAuthPath+"/authorize?"+authQuery.Encode(), "", "", ""), 200)
		match := regexp.MustCompile(`name="attempt" value="([A-Za-z0-9_-]+)"`).FindStringSubmatch(rec.Body.String())
		if !strings.Contains(rec.Body.String(), `<form method="post" action="/oauth/footprints/authorize">`) {
			t.Fatal("browser form must post to a clean authorization path")
		}
		cookies := rec.Result().Cookies()
		if len(match) != 2 || len(cookies) != 1 || !cookies[0].Secure || !cookies[0].HttpOnly {
			t.Fatal("authorization attempt is not bound to a protected browser cookie")
		}
		return match[1], cookies[0]
	}
	browser := func(attempt string, cookie *http.Cookie, fields url.Values, want int) *httptest.ResponseRecorder {
		t.Helper()
		fields.Set("attempt", attempt)
		return status(request("POST", footprintOAuthPath+"/authorize", fields.Encode(), "application/x-www-form-urlencoded", "", cookie), want)
	}
	allow := func(detailed bool) string {
		t.Helper()
		attempt, cookie := start()
		browser(attempt, cookie, url.Values{"action": {"allow"}}, 400)
		browser(attempt, &http.Cookie{Name: cookie.Name, Value: footprintOAuthSecret("")}, url.Values{"action": {"send"}, "email": {email}}, 410)
		browser(attempt, cookie, url.Values{"action": {"send"}, "email": {email}}, 200)
		consent := browser(attempt, cookie, url.Values{"action": {"verify"}, "code": {"123456"}}, 200)
		if !strings.Contains(consent.Body.String(), "Read footprint summaries") || !strings.Contains(consent.Body.String(), email) {
			t.Fatal("consent must show verified identity and scope")
		}
		fields := url.Values{"action": {"allow"}}
		if detailed {
			if !strings.Contains(consent.Body.String(), `type="checkbox" name="share_day_replay" value="yes"`) {
				t.Fatal("detailed replay must be offered as an explicit, unchecked consent")
			}
			fields.Set("share_day_replay", "yes")
		}
		approved := browser(attempt, cookie, fields, 303)
		location, err := url.Parse(approved.Header().Get("Location"))
		if err != nil || !strings.HasPrefix(location.String(), callback+"?") ||
			location.Query().Get("state") != "/oauth-test" || location.Query().Get("iss") != issuer ||
			location.Query().Get("code") == "" {
			t.Fatal("authorization callback failed to preserve state and issuer")
		}
		return location.Query().Get("code")
	}
	token := func(values url.Values, want int) map[string]any {
		t.Helper()
		return jsonMap(status(request("POST", footprintOAuthPath+"/token", values.Encode(), "application/x-www-form-urlencoded", ""), want))
	}
	exchange := func(code string) url.Values {
		return url.Values{"grant_type": {"authorization_code"}, "code": {code}, "code_verifier": {verifier},
			"client_id": {clientID}, "redirect_uri": {callback}, "resource": {resource}}
	}
	firstCode := allow(false)
	exchangeForm := exchange(firstCode)
	exchangeForm.Set("code_verifier", footprintOAuthSecret(""))
	token(exchangeForm, 400)
	exchangeForm = exchange(firstCode)
	exchangeForm.Set("resource", issuer+"/mcp")
	token(exchangeForm, 400)
	exchangeForm = exchange(firstCode)
	exchangeForm.Set("redirect_uri", "http://127.0.0.1:2345/callback/roamorrow-test")
	token(exchangeForm, 400)
	exchangeForm = exchange(firstCode)
	exchangeForm.Set("client_id", footprintOAuthSecret("rm_client_"))
	token(exchangeForm, 400)
	pair := token(exchange(firstCode), 200)
	access := pair["access_token"].(string)
	refresh := pair["refresh_token"].(string)
	token(exchange(firstCode), 400)
	if !strings.HasPrefix(access, footprintAccessPrefix) || pair["scope"] != footprintOAuthScope {
		t.Fatal("incorrect issued credential scope")
	}
	catalog := mcp(access, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, 200)
	tools := jsonMap(catalog)["result"].(map[string]any)["tools"].([]any)
	if len(tools) != 1 || tools[0].(map[string]any)["name"] != "get_footprint_day" {
		t.Fatal("summary token advertised an unauthorized tool")
	}
	denied := mcp(access, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_visits","arguments":{}}}`, 200)
	if jsonMap(denied)["result"].(map[string]any)["isError"] != true {
		t.Fatal("summary token bypassed catalog scope")
	}
	const replay = `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_footprint_timeline","arguments":{"date":"2024-04-20","time_zone":"Asia/Shanghai"}}}`
	readReplay := func(access string, allowed bool) map[string]any {
		t.Helper()
		result := jsonMap(mcp(access, replay, 200))["result"].(map[string]any)
		if (result["isError"] != true) != allowed {
			t.Fatalf("detailed replay permission did not match browser consent (allowed=%t)", allowed)
		}
		if !allowed {
			return nil
		}
		return result["structuredContent"].(map[string]any)
	}
	readReplay(access, false)
	detailed := token(exchange(allow(true)), 200)
	replayAccess := detailed["access_token"].(string)
	detailCatalog := jsonMap(mcp(replayAccess, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, 200))
	catalogJSON, _ := json.Marshal(detailCatalog)
	if !strings.Contains(string(catalogJSON), "get_footprint_timeline") || strings.Contains(string(catalogJSON), "list_track_points") {
		t.Fatal("detailed consent must expose the day-specific tool only")
	}
	result := readReplay(replayAccess, true)
	if result["coverage"] != "unknown" {
		t.Fatal("an empty day cannot establish coverage")
	}
	readReplay(access, false)

	upload := func(bearer string, records []footprint) {
		t.Helper()
		payload, err := json.Marshal(gin.H{"records": records})
		if err != nil {
			t.Fatal(err)
		}
		status(request("POST", "/v1/footprints/sync", string(payload), "application/json", bearer), 200)
	}
	at := time.Date(2024, 4, 19, 16, 30, 0, 0, time.UTC)
	departure := at.Add(-15 * time.Minute).UnixMilli()
	lat, lon, farLat, accuracy := 31.23, 121.47, 31.24, 10.0
	const segment = "20240000-0000-4000-8000-000000000001"
	const otherSegment = "20240000-0000-4000-8000-000000000002"
	records := []footprint{{ID: "20240000-0000-4000-8000-000000000010", Kind: "visit",
		At: at.Add(-45 * time.Minute).UnixMilli(), End: &departure, Latitude: &lat, Longitude: &lon,
		Accuracy: &accuracy, Label: "Example Coffee · Riverside", ConfirmedPurpose: "meeting", City: "上海", Version: 1}}
	for i, elapsed := range []time.Duration{0, 6, 12, 13} {
		point := footprint{ID: fmt.Sprintf("20240000-0000-4000-8000-%012d", i+11), Kind: "point",
			At: at.Add(elapsed * time.Minute).UnixMilli(), Latitude: &lat, Longitude: &lon, Accuracy: &accuracy,
			Segment: segment, Version: 1}
		if i == 3 {
			point.Latitude, point.Segment = &farLat, otherSegment
		}
		records = append(records, point)
	}
	t.Cleanup(func() {
		_, _ = db.Exec(`DELETE FROM harness.footprints WHERE user_id IN ($1,$2)`, owner, alternate)
	})
	upload("account-owner", records)
	upload("account-alternate", []footprint{records[4]})
	latestUpload := now.Add(time.Minute).Truncate(time.Microsecond)
	if _, err := db.Exec(`UPDATE harness.footprints SET received_at=$1 WHERE user_id=$2 AND id=$3`,
		latestUpload, owner, records[4].ID); err != nil {
		t.Fatal(err)
	}
	summaryCall := strings.Replace(replay, "get_footprint_timeline", "get_footprint_day", 1)
	summaryBody := mcp(access, summaryCall, 200).Body.String()
	if strings.Contains(summaryBody, "confirmed_purpose") || strings.Contains(summaryBody, "meeting") || strings.Contains(summaryBody, records[0].Label) || strings.Contains(summaryBody, "coordinates") {
		t.Fatal("existing summary exposed precise fields")
	}
	summaryVisit := jsonMap(mcp(access, summaryCall, 200))["result"].(map[string]any)["structuredContent"].(map[string]any)["visits"].([]any)[0].(map[string]any)
	if summaryVisit["duration_seconds"] != float64(1800) || summaryVisit["duration_in_day_seconds"] != float64(900) ||
		summaryVisit["arrival_local"] != "2024-04-19T23:45:00+08:00" || summaryVisit["departure_local"] != "2024-04-20T00:15:00+08:00" ||
		summaryVisit["place_evidence"] != "area_only" || summaryVisit["accuracy_meters"] != nil {
		t.Fatal("summary needs local times and durations without precise place evidence")
	}
	result = readReplay(replayAccess, true)
	visits := result["visits"].([]any)
	if len(visits) != 1 {
		t.Fatal("replay must show the cross-midnight visit")
	}
	visit := visits[0].(map[string]any)
	pin := visit["coordinates"].([]any)
	if visit["confirmed_purpose"] != "meeting" || visit["label"] != records[0].Label || visit["duration_seconds"] != float64(1800) ||
		visit["duration_in_day_seconds"] != float64(900) || pin[0] != lon || pin[1] != lat {
		t.Fatal("named visit must provide a map pin and compute the full and in-day durations")
	}
	for _, value := range []string{"probably coffee", "HOME", "  "} {
		invalid := records[0]
		invalid.ConfirmedPurpose = value
		if invalid.valid(time.Now()) {
			t.Fatal("unknown activity must not become confirmed evidence")
		}
	}
	if visit["place_evidence"] != "saved_label" || visit["accuracy_meters"] != accuracy || visit["departure_status"] != "estimated" {
		t.Fatal("detailed visit lost the name source or location precision")
	}
	counts := result["day_counts"].(map[string]any)
	if counts["track_points"] != float64(4) || counts["visits"] != float64(1) || result["upload_state"] != "unknown" {
		t.Fatal("overview must distinguish synced records from evidence of device upload")
	}
	t.Cleanup(func() {
		_, _ = db.Exec("DELETE FROM harness.footprint_day_receipt_transitions WHERE user_id=$1 AND day_start=$2", owner, at.Add(-30*time.Minute))
	})
	for i, state := range []string{"synced", "pending"} {
		_, err := db.Exec(`INSERT INTO harness.footprint_day_receipt_transitions
            (user_id,device_id,day_start,day_end,state,observed_at,observed_through,received_at)
            VALUES ($1,$2,$3,$4,$5,$4,$4,$6)`, owner, records[i].ID, at.Add(-30*time.Minute), at.Add(23*time.Hour+30*time.Minute), state, now.Add(-time.Second))
		if err != nil {
			t.Fatal(err)
		}
		reported := readReplay(replayAccess, true)
		if reported["upload_state"] != state || reported["upload_scope"] != "reporting_devices_only" || reported["upload_report_received_at"] == nil || reported["coverage"] != "partial" {
			t.Fatal("a pending device takes precedence and a synced queue never proves capture coverage")
		}
	}
	possible := result["possible_stops"].([]any)
	if len(possible) != 1 || possible[0].(map[string]any)["observation_span_seconds"] != float64(720) {
		t.Fatal("sparse points need a possible stop with an observation span")
	}
	replayRequest := func(args gin.H) map[string]any {
		t.Helper()
		args["date"], args["time_zone"] = "2024-04-20", "Asia/Shanghai"
		req, _ := json.Marshal(gin.H{"jsonrpc": "2.0", "id": 1, "method": "tools/call",
			"params": gin.H{"name": "get_footprint_timeline", "arguments": args}})
		return jsonMap(mcp(replayAccess, string(req), 200))["result"].(map[string]any)["structuredContent"].(map[string]any)
	}
	page := replayRequest(gin.H{"section": "route", "limit": 2})
	if receipt := page["latest_received_at"]; receipt != latestUpload.Format(time.RFC3339Nano) {
		t.Fatal("day receipt must include records beyond the current page")
	}
	nextPage := replayRequest(gin.H{"section": "route", "limit": 2, "cursor": page["route_next_cursor"]})
	if nextPage["route_next_cursor"] != nil {
		t.Fatal("route pagination included another owner's point")
	}
	features := nextPage["route"].(map[string]any)["features"].([]any)
	if len(features) != 2 || features[0].(map[string]any)["geometry"].(map[string]any)["type"] != "LineString" ||
		features[1].(map[string]any)["geometry"].(map[string]any)["type"] != "Point" {
		t.Fatal("route must preserve the connection across pages and break at a new segment")
	}
	coords := features[0].(map[string]any)["geometry"].(map[string]any)["coordinates"].([]any)[0].([]any)
	if coords[0] != lon || coords[1] != lat {
		t.Fatal("route uses incorrect GeoJSON coordinate order")
	}
	t.Run("GPX walk through the official MCP client", func(t *testing.T) {
		assertFootprintWalkReplay(t, r, replayAccess, func(records []footprint) {
			upload("account-owner", records)
		})
	})
	closeAt := at.Add(20 * time.Minute).UnixMilli()
	overlap := footprint{ID: "20240000-0000-4000-8000-000000000020", Kind: "visit",
		At: at.UnixMilli(), End: &closeAt, Latitude: &farLat, Longitude: &lon, Version: 1}
	upload("account-owner", []footprint{overlap})
	if len(readReplay(replayAccess, true)["possible_stops"].([]any)) != 1 {
		t.Fatal("a faraway concurrent visit must not hide the possible stop")
	}
	instant := at.Add(6 * time.Minute).UnixMilli()
	overlap.At, overlap.End, overlap.Latitude, overlap.Version = instant, &instant, &lat, 2
	upload("account-owner", []footprint{overlap})
	if len(readReplay(replayAccess, true)["possible_stops"].([]any)) != 1 {
		t.Fatal("an instantaneous visit must not erase the observation window")
	}
	overlap.End, overlap.Version = &closeAt, 3
	upload("account-owner", []footprint{overlap})
	if len(readReplay(replayAccess, true)["possible_stops"].([]any)) != 0 {
		t.Fatal("a nearby completed visit supersedes the overlapping possible stop")
	}
	openVisit := footprint{ID: "20240000-0000-4000-8000-000000000021", Kind: "visit",
		At: instant + 1000, Latitude: &lat, Longitude: &lon, Version: 1}
	upload("account-owner", []footprint{openVisit})
	first := replayRequest(gin.H{"limit": 2})
	totals := first["day_counts"].(map[string]any)
	if totals["visits"] != float64(3) || totals["visits_without_departure"] != float64(1) || totals["visits_without_label"] != float64(2) || first["visit_next_cursor"] == nil {
		t.Fatal("day counts must include visits beyond the page")
	}
	next := replayRequest(gin.H{"section": "visits", "cursor": first["visit_next_cursor"]})
	open := next["visits"].([]any)[0].(map[string]any)
	if open["departure_status"] != "unknown" || open["duration_seconds"] != nil || open["departure_local"] != nil ||
		open["place_evidence"] != "coordinates_only" || open["overlaps_prior_visit"] != true {
		t.Fatal("an unnamed, overlapping arrival on the next page is not a timed venue visit")
	}
	// Overlapping observations from different devices must not inflate the day.
	// The nested interval and the extension land beyond the first page.
	addVisit := func(id string, arrival, departure time.Duration) {
		end := at.Add(departure).UnixMilli()
		upload("account-owner", []footprint{{ID: id, Kind: "visit", At: at.Add(arrival).UnixMilli(), End: &end, Latitude: &farLat, Longitude: &lon, Version: 1}})
	}
	addVisit("20240000-0000-4000-8000-000000000022", 7*time.Minute, 10*time.Minute)
	addVisit("20240000-0000-4000-8000-000000000023", 18*time.Minute, 25*time.Minute)
	limitedSummary := strings.Replace(summaryCall, `"date":`, `"limit":1,"date":`, 1)
	overview := jsonMap(mcp(access, limitedSummary, 200))["result"].(map[string]any)["structuredContent"].(map[string]any)
	for _, page := range []map[string]any{overview, replayRequest(gin.H{"limit": 1})} {
		stats, ok := page["visit_summary"].(map[string]any)
		if !ok || stats["records"] != float64(5) || stats["unknown_departures"] != float64(1) ||
			stats["union_seconds"] != float64((15+19)*60) || stats["overcount_seconds"] != float64(5*60) {
			t.Fatalf("want day-wide non-additive duration across midnight and pages, got %v", stats)
		}
	}
	mcp(refresh, ping, 401)
	ownerStatus := jsonMap(status(request("GET", "/v1/footprints/status", "", "", "account-owner"), 200))
	otherStatus := jsonMap(status(request("GET", "/v1/footprints/status", "", "", "account-alternate"), 200))
	if ownerStatus["oauth_connected"] != true || ownerStatus["agent_access"] != false || otherStatus["oauth_connected"] != false {
		t.Fatal("authorization status crossed an account or grant type")
	}

	now = now.Add(footprintAccessTTL + time.Second)
	mcp(access, ping, 401)
	refreshForm := url.Values{"grant_type": {"refresh_token"}, "client_id": {clientID}, "refresh_token": {refresh}}
	pair = token(refreshForm, 200) // The sole resource is also bound when omitted by the client.
	detailRefresh := url.Values{"grant_type": {"refresh_token"}, "client_id": {clientID}, "refresh_token": {detailed["refresh_token"].(string)}}
	refreshedDetail := token(detailRefresh, 200)["access_token"].(string)
	readReplay(refreshedDetail, true)
	newAccess, newRefresh := pair["access_token"].(string), pair["refresh_token"].(string)
	readReplay(newAccess, false)
	if newRefresh == refresh || newAccess == access {
		t.Fatal("refresh did not rotate both credentials")
	}
	mcp(newAccess, ping, 200)
	token(refreshForm, 400)
	mcp(newAccess, ping, 401) // Replay invalidates the token family.

	pair = token(exchange(allow(false)), 200)
	access = pair["access_token"].(string)
	refreshForm.Set("refresh_token", pair["refresh_token"].(string))
	status(request("DELETE", "/v1/footprints/oauth", "", "", "account-alternate"), 200)
	mcp(access, ping, 200)
	status(request("DELETE", "/v1/footprints/oauth", "", "", "account-owner"), 200)
	mcp(access, ping, 401)
	mcp(refreshedDetail, ping, 401)
	token(refreshForm, 400)
}
