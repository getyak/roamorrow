package harness

import (
	"bytes"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"image"
	"image/jpeg"
	"net/http/httptest"
	"os"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
)

func TestFootprintsLiveChain(t *testing.T) {
	dsn := os.Getenv("FOOTPRINTS_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("requires a dedicated PostgreSQL database with footprint migrations")
	}
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal("cannot open test database")
	}
	defer db.Close()
	gin.SetMode(gin.TestMode)
	const owner = "c52f1cf1-c17e-455c-a88e-b91220140294"
	const other = "01e77b6b-1b47-4fad-a7e0-ceaf676ec967"
	const entry = "d8209ac2-336a-46c2-a741-06c1dee02322"
	const photo = "c4222f44-4960-4b74-8c84-5a09551a8f6a"
	const segment = "0a9873c2-cc3a-4604-874a-7eccd2ab47c5"
	t.Cleanup(func() {
		for _, table := range []string{"harness.footprint_grants", "harness.footprints"} {
			cleanup, err := sql.Open("postgres", dsn)
			if err == nil {
				_, _ = cleanup.Exec("DELETE FROM "+table+" WHERE user_id IN ($1,$2)", owner, other)
				_ = cleanup.Close()
			}
		}
	})
	s := NewServer(Config{}, NewPostgresStore(db), db)
	s.verifier = &fakeVerifier{tokens: map[string]Identity{"owner": {ID: owner}, "other": {ID: other}}}
	r := gin.New()
	s.Register(r)
	post := func(method, path, auth string, body any, status int) map[string]any {
		t.Helper()
		input, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		req := httptest.NewRequest(method, path, bytes.NewReader(input))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "application/json, text/event-stream")
		req.Header.Set("Authorization", "Bearer "+auth)
		out := httptest.NewRecorder()
		r.ServeHTTP(out, req)
		if out.Code != status {
			t.Fatalf("%s %s returned %d, expected %d", method, path, out.Code, status)
		}
		var decoded map[string]any
		if err := json.Unmarshal(out.Body.Bytes(), &decoded); err != nil {
			t.Fatal(err)
		}
		return decoded
	}
	grant := func(auth string, raw bool) string {
		return post("POST", "/v1/footprints/grant", auth, gin.H{"raw_tracks": raw, "photo_previews": raw}, 200)["token"].(string)
	}
	rpc := func(auth, tool string, args any) map[string]any {
		return post("POST", "/mcp/footprints", auth, gin.H{"jsonrpc": "2.0", "id": 1, "method": "tools/call",
			"params": gin.H{"name": tool, "arguments": args}}, 200)["result"].(map[string]any)
	}
	now := time.Now().UTC().Truncate(time.Millisecond)
	millis := now.Add(-time.Minute).UnixMilli()
	lat, lon := 18.79, 98.99
	point := footprint{ID: entry, Kind: "point", At: millis, Latitude: &lat, Longitude: &lon, Segment: segment, Version: 1}
	var buf bytes.Buffer
	if err := jpeg.Encode(&buf, image.NewRGBA(image.Rect(0, 0, 8, 8)), nil); err != nil {
		t.Fatal(err)
	}
	p := footprint{ID: photo, Kind: "photo", At: -86400000, Preview: buf.Bytes(), Version: 1}
	batch := gin.H{"records": []footprint{point, p}}
	post("POST", "/v1/footprints/sync", "owner", batch, 200)
	post("POST", "/v1/footprints/sync", "owner", batch, 200)
	read := gin.H{"from": now.Add(-time.Hour), "to": now.Add(time.Hour)}
	post("GET", "/v1/footprints/status", "invalid", nil, 401)
	status := post("GET", "/v1/footprints/status", "owner", nil, 200)
	if status["track_points"] != float64(1) || status["visits"] != float64(0) ||
		status["favorite_photos"] != float64(1) || status["latest_received_at_ms"] == nil ||
		status["agent_access"] != false {
		t.Fatalf("unexpected owner status: %v", status)
	}
	first := grant("owner", false)
	limitedCatalog := post("POST", "/mcp/footprints", first, gin.H{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}, 200)
	for _, tool := range limitedCatalog["result"].(map[string]any)["tools"].([]any) {
		name := tool.(map[string]any)["name"]
		if name == "list_track_points" || name == "get_photo_preview" {
			t.Fatal("limited grant advertised tools outside its scope")
		}
	}
	otherStatus := post("GET", "/v1/footprints/status", "other", nil, 200)
	if otherStatus["track_points"] != float64(0) || otherStatus["favorite_photos"] != float64(0) ||
		otherStatus["latest_received_at_ms"] != nil || otherStatus["agent_access"] != false {
		t.Fatalf("status crossed the account boundary: %v", otherStatus)
	}
	firstFeed := rpc(first, "list_footprint_changes", gin.H{"cursor": "0"})["structuredContent"].(map[string]any)
	firstRecords := firstFeed["records"].([]any)
	if len(firstRecords) != 1 || firstRecords[0].(map[string]any)["id"] != photo || firstRecords[0].(map[string]any)["preview"] != nil {
		t.Fatal("default feed crossed its grant scope or included thumbnail bytes")
	}
	if rpc(first, "list_track_points", read)["isError"] != true {
		t.Fatal("default grant exposed exact track points")
	}
	if rpc(first, "get_photo_preview", gin.H{"id": photo})["isError"] != true {
		t.Fatal("default grant exposed image")
	}
	second := grant("owner", true)
	digest := sha256.Sum256([]byte(second))
	var persistent bool
	if err := db.QueryRow(`SELECT expires_at IS NULL FROM harness.footprint_grants WHERE digest=$1`, digest[:]).Scan(&persistent); err != nil || !persistent {
		t.Fatal("grant must survive calendar expiry and process restart")
	}
	page := rpc(second, "list_footprint_changes", gin.H{"cursor": "0", "limit": 1})["structuredContent"].(map[string]any)
	if len(page["records"].([]any)) != 1 || page["has_more"] != true {
		t.Fatal("feed must page without losing later changes")
	}
	snapshot := rpc(second, "list_footprint_changes", gin.H{})["structuredContent"].(map[string]any)
	if len(snapshot["records"].([]any)) != 0 {
		t.Fatal("a new live reader must start at the current cursor")
	}
	rows := rpc(second, "list_track_points", read)["structuredContent"].(map[string]any)["records"].([]any)
	if len(rows) != 1 || rows[0].(map[string]any)["id"] != entry {
		t.Fatal("track sync or replay failed")
	}
	content := rpc(second, "get_photo_preview", gin.H{"id": photo})["content"].([]any)
	if len(content) != 2 || content[1].(map[string]any)["data"] != base64.StdEncoding.EncodeToString(buf.Bytes()) {
		t.Fatal("photo preview did not round-trip")
	}
	otherGrant := grant("other", true)
	otherFeed := rpc(otherGrant, "list_footprint_changes", gin.H{"cursor": "0"})["structuredContent"].(map[string]any)
	if len(otherFeed["records"].([]any)) != 0 {
		t.Fatal("feed crossed owner boundary")
	}
	if rpc(otherGrant, "get_photo_preview", gin.H{"id": photo})["isError"] != true {
		t.Fatal("photo crossed owner boundary")
	}
	p.Deleted, p.Version, p.Preview = true, 2, nil
	post("POST", "/v1/footprints/sync", "owner", gin.H{"records": []footprint{p}}, 200)
	post("POST", "/v1/footprints/sync", "owner", batch, 200)
	status = post("GET", "/v1/footprints/status", "owner", nil, 200)
	if status["favorite_photos"] != float64(0) || status["agent_access"] != true {
		t.Fatalf("status did not reflect the tombstone and active grant: %v", status)
	}
	updates := rpc(second, "list_footprint_changes", gin.H{"cursor": snapshot["next_cursor"]})["structuredContent"].(map[string]any)
	changes := updates["records"].([]any)
	if len(changes) != 1 || changes[0].(map[string]any)["deleted"] != true || changes[0].(map[string]any)["id"] != photo {
		t.Fatal("resuming from cursor missed the photo removal or emitted a replay")
	}
	if rpc(second, "get_photo_preview", gin.H{"id": photo})["isError"] != true {
		t.Fatal("old upload resurrected the photo")
	}
	dayArgs := gin.H{"date": "2024-04-20", "time_zone": "Asia/Shanghai", "limit": 1}
	arrival := time.Date(2024, 4, 19, 15, 45, 0, 0, time.UTC).UnixMilli()
	departure := time.Date(2024, 4, 19, 16, 15, 0, 0, time.UTC).UnixMilli()
	firstVisit := footprint{ID: "50000000-0000-4000-8000-000000000001", Kind: "visit",
		At: arrival, End: &departure, Latitude: &lat, Longitude: &lon, City: "杭州", District: "西湖区",
		Label: "Private journal label", Version: 1}
	secondVisit := firstVisit
	secondVisit.ID = "50000000-0000-4000-8000-000000000002"
	secondVisit.At, secondVisit.End = departure, nil
	post("POST", "/v1/footprints/sync", "owner", gin.H{"records": []footprint{firstVisit, secondVisit}}, 200)
	day := rpc(second, "get_footprint_day", dayArgs)["structuredContent"].(map[string]any)
	dayVisits := day["visits"].([]any)
	if day["coverage"] != "partial" || len(dayVisits) != 1 || day["next_cursor"] == nil {
		t.Fatalf("expected the first visit and a continuation: %v", day)
	}
	firstSummary := dayVisits[0].(map[string]any)
	if firstSummary["arrival"] != "2024-04-19T15:45:00Z" || firstSummary["district"] != "西湖区" {
		t.Fatalf("cross-midnight visit lost its original timestamp or district: %v", firstSummary)
	}
	for _, key := range []string{"latitude", "longitude", "label", "device_id", "id"} {
		if _, ok := firstSummary[key]; ok {
			t.Fatalf("summary exposed %s", key)
		}
	}
	otherDay := rpc(otherGrant, "get_footprint_day", dayArgs)["structuredContent"].(map[string]any)
	if otherDay["coverage"] != "unknown" || len(otherDay["visits"].([]any)) != 0 {
		t.Fatal("empty result inferred completeness or crossed the owner boundary")
	}
	dayArgs["cursor"] = day["next_cursor"]
	nextDay := rpc(second, "get_footprint_day", dayArgs)["structuredContent"].(map[string]any)
	if len(nextDay["visits"].([]any)) != 1 || nextDay["next_cursor"] != nil {
		t.Fatalf("next visit not found: %v", nextDay)
	}
	firstRestore := post("GET", "/v1/footprints/history?limit=1", "owner", nil, 200)
	if len(firstRestore["records"].([]any)) != 1 || firstRestore["has_more"] != true {
		t.Fatal("owner history failed to page")
	}
	restored := post("GET", "/v1/footprints/history?cursor="+firstRestore["next_cursor"].(string), "owner", nil, 200)
	restoreRecords := restored["records"].([]any)
	if len(restoreRecords) != 3 || restored["has_more"] != false || restoreRecords[0].(map[string]any)["deleted"] != true {
		t.Fatal("restoring did not include subsequent records and tombstones")
	}
	isolated := post("GET", "/v1/footprints/history", "other", nil, 200)
	if len(isolated["records"].([]any)) != 0 {
		t.Fatal("owner history crossed the account boundary")
	}

	removed := []footprint{
		{ID: point.ID, Kind: point.Kind, At: point.At, Segment: point.Segment, Version: point.Version, Deleted: true},
		{ID: firstVisit.ID, Kind: firstVisit.Kind, At: firstVisit.At, Version: firstVisit.Version, Deleted: true},
	}
	post("POST", "/v1/footprints/sync", "owner", gin.H{"records": removed}, 200)
	point.Version++
	firstVisit.Version++
	post("POST", "/v1/footprints/sync", "owner", gin.H{"records": []footprint{point, firstVisit}}, 200)
	status = post("GET", "/v1/footprints/status", "owner", nil, 200)
	if status["track_points"] != float64(0) || status["visits"] != float64(1) {
		t.Fatalf("removed entries returned or the other visit was lost: %v", status)
	}
	if points := rpc(second, "list_track_points", read)["structuredContent"].(map[string]any)["records"].([]any); len(points) != 0 {
		t.Fatal("deleted track point is still visible")
	}
	// A missing favorite can be added again. A deliberate removal must win
	// even when a second device has a newer clock or rescans a stale library.
	reimport := p
	reimport.Deleted, reimport.Version, reimport.Preview = false, 4, buf.Bytes()
	post("POST", "/v1/footprints/sync", "owner", gin.H{"records": []footprint{reimport}}, 200)
	if rpc(second, "get_photo_preview", gin.H{"id": photo})["isError"] == true {
		t.Fatal("automatic favorite removal prevented a later reimport")
	}
	p.ManualRemoval, p.Version = true, 3
	post("POST", "/v1/footprints/sync", "owner", gin.H{"records": []footprint{p}}, 200)
	automatic := p
	automatic.ManualRemoval, automatic.Version = false, 5
	reimport.Version = 6
	post("POST", "/v1/footprints/sync", "owner", gin.H{"records": []footprint{automatic, reimport}}, 200)
	if rpc(second, "get_photo_preview", gin.H{"id": photo})["isError"] != true {
		t.Fatal("a later rescan resurrected a manually removed photo")
	}
	restored = post("GET", "/v1/footprints/history", "owner", nil, 200)
	foundRemoval := false
	for _, raw := range restored["records"].([]any) {
		row := raw.(map[string]any)
		if row["id"] == photo {
			foundRemoval = row["deleted"] == true && row["manualRemoval"] == true &&
				row["version"] == float64(4) && row["preview"] == nil
		}
	}
	if !foundRemoval {
		t.Fatal("a restoring device cannot distinguish the manual photo removal")
	}
	post("POST", "/mcp/footprints", first, gin.H{"jsonrpc": "2.0", "id": 1, "method": "ping"}, 401)
	post("DELETE", "/v1/footprints/grant", "owner", nil, 200)
	if post("GET", "/v1/footprints/status", "owner", nil, 200)["agent_access"] != false {
		t.Fatal("status retained a revoked grant")
	}
	post("POST", "/mcp/footprints", second, gin.H{"jsonrpc": "2.0", "id": 1, "method": "ping"}, 401)
}

func TestFootprintManualPhotoRemovalValidation(t *testing.T) {
	now := time.Now().UTC()
	removed := footprint{
		ID: "c4222f44-4960-4b74-8c84-5a09551a8f6a", Kind: "photo", At: now.UnixMilli(),
		Version: 2, Deleted: true, ManualRemoval: true,
	}
	if !removed.valid(now) {
		t.Fatal("explicitly removed photo rejected")
	}
	invalid := removed
	invalid.Kind = "visit"
	if invalid.valid(now) {
		t.Fatal("photo exclusion accepted for a visit")
	}
	invalid = removed
	invalid.Preview = []byte("private")
	if invalid.valid(now) {
		t.Fatal("photo tombstone retained image data")
	}
	invalid = removed
	invalid.Deleted = false
	var imageData bytes.Buffer
	if err := jpeg.Encode(&imageData, image.NewRGBA(image.Rect(0, 0, 8, 8)), nil); err != nil {
		t.Fatal(err)
	}
	invalid.Preview = imageData.Bytes()
	if invalid.valid(now) {
		t.Fatal("photo exclusion accepted for a live preview")
	}
}

func TestFootprintMovementDeletionValidation(t *testing.T) {
	now := time.Now().UTC()
	point := footprint{
		ID: "d8209ac2-336a-46c2-a741-06c1dee02322", Segment: "0a9873c2-cc3a-4604-874a-7eccd2ab47c5",
		Kind: "point", At: now.UnixMilli(), Version: 2, Deleted: true,
	}
	visit := point
	visit.Kind, visit.Segment = "visit", ""
	if !point.valid(now) || !visit.valid(now) {
		t.Fatal("valid movement deletions must be accepted")
	}
	latitude := 18.79
	visit.Latitude, visit.Longitude = &latitude, &latitude
	if visit.valid(now) {
		t.Fatal("deleted visits must not carry coordinates")
	}
	point.Segment = "not-a-uuid"
	if point.valid(now) {
		t.Fatal("malformed route segment must be rejected")
	}
}

func TestClearFootprintRoutesRequiresAuthentication(t *testing.T) {
	server := NewServer(Config{}, nil, nil)
	server.verifier = &fakeVerifier{tokens: map[string]Identity{}}
	router := gin.New()
	server.Register(router)
	request := httptest.NewRequest("DELETE", "/v1/footprints/routes", nil)
	response := httptest.NewRecorder()
	router.ServeHTTP(response, request)
	if response.Code != 401 {
		t.Fatalf("anonymous route cleanup returned %d, want 401", response.Code)
	}
}

func TestFootprintRouteClearance(t *testing.T) {
	dsn := os.Getenv("FOOTPRINTS_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("requires a dedicated PostgreSQL database with footprint migrations")
	}
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	const owner = "877f1729-92cb-41ef-8656-da918e73cae7"
	const other = "a73797e3-3db5-42ea-ba05-b0ba8496f802"
	server := NewServer(Config{}, NewPostgresStore(db), db)
	server.verifier = &fakeVerifier{tokens: map[string]Identity{"owner": {ID: owner}, "other": {ID: other}}}
	router := gin.New()
	server.Register(router)
	invoke := func(method, path, identity string, payload any, want int) map[string]any {
		t.Helper()
		body, err := json.Marshal(payload)
		if err != nil {
			t.Fatal(err)
		}
		req := httptest.NewRequest(method, path, bytes.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+identity)
		req.Header.Set("Content-Type", "application/json")
		res := httptest.NewRecorder()
		router.ServeHTTP(res, req)
		if res.Code != want {
			t.Fatalf("%s %s returned %d, want %d", method, path, res.Code, want)
		}
		var result map[string]any
		if err := json.Unmarshal(res.Body.Bytes(), &result); err != nil {
			t.Fatal(err)
		}
		return result
	}
	defer func() {
		for _, table := range []string{"harness.footprint_route_clearances", "harness.footprint_grants", "harness.footprints"} {
			_, _ = db.Exec("DELETE FROM "+table+" WHERE user_id IN ($1,$2)", owner, other)
		}
	}()

	cutoff := time.Now().Add(-time.Minute).UnixMilli()
	lat, lon := 31.72, 113.37
	first := footprint{ID: "3c2cc3af-4173-4d6c-a453-1698283a262e", Kind: "point", At: cutoff,
		Latitude: &lat, Longitude: &lon, Segment: "20206a98-b39c-428e-90e9-a7fa6e21ffea", Version: 1}
	visit := footprint{ID: "6d532e19-c8b5-4358-bd0c-3968bde26a80", Kind: "visit", At: cutoff - 1000,
		Latitude: &lat, Longitude: &lon, Version: 1}
	var photoBytes bytes.Buffer
	if err := jpeg.Encode(&photoBytes, image.NewRGBA(image.Rect(0, 0, 4, 4)), nil); err != nil {
		t.Fatal(err)
	}
	photo := footprint{ID: "e0835e5e-2a33-4f9a-9c37-ab2c8ecfa8f5", Kind: "photo", At: cutoff - 2000,
		Preview: photoBytes.Bytes(), Version: 1}
	invoke("POST", "/v1/footprints/sync", "owner", gin.H{"records": []footprint{first, visit, photo}}, 200)
	invoke("POST", "/v1/footprints/sync", "other", gin.H{"records": []footprint{first}}, 200)
	invoke("POST", "/v1/footprints/grant", "owner", gin.H{"raw_tracks": true}, 200)
	original := invoke("GET", "/v1/footprints/history", "owner", nil, 200)
	cursor := original["next_cursor"].(string)
	invoke("DELETE", "/v1/footprints/routes", "owner", gin.H{"through_ms": 0}, 400)
	cleared := invoke("DELETE", "/v1/footprints/routes", "owner", gin.H{"through_ms": cutoff}, 200)
	if cleared["routes_cleared_through_ms"] != float64(cutoff) {
		t.Fatal("cleanup did not confirm its requested boundary")
	}
	page := invoke("GET", "/v1/footprints/history?cursor="+cursor, "owner", nil, 200)
	if page["next_cursor"] != cursor || len(page["records"].([]any)) != 0 || page["routes_cleared_through_ms"] != float64(cutoff) {
		t.Fatal("an already caught-up device did not receive the cleanup boundary")
	}

	stale := first
	stale.ID = "bdc1f689-e83b-436c-a4f6-ce5e87c8b692"
	stale.At--
	fresh := first
	fresh.ID = "cda64dc5-5faf-4690-9eaa-5f899cb80550"
	fresh.At++
	upload := invoke("POST", "/v1/footprints/sync", "owner", gin.H{"records": []footprint{first, stale, fresh}}, 200)
	if upload["received"] != float64(3) {
		t.Fatal("cleanup left a stale client stuck uploading the removed batch")
	}
	invoke("DELETE", "/v1/footprints/routes", "owner", gin.H{"through_ms": cutoff - 1}, 200)
	status := invoke("GET", "/v1/footprints/status", "owner", nil, 200)
	if status["track_points"] != float64(1) || status["visits"] != float64(1) ||
		status["favorite_photos"] != float64(1) || status["agent_access"] != true {
		t.Fatalf("cleanup lost unrelated records or resurrected a route: %v", status)
	}
	page = invoke("GET", "/v1/footprints/history", "owner", nil, 200)
	for _, row := range page["records"].([]any) {
		record := row.(map[string]any)
		if record["kind"] == "point" && record["id"] != fresh.ID {
			t.Fatal("a removed point returned in a full restore")
		}
	}
	otherPage := invoke("GET", "/v1/footprints/history", "other", nil, 200)
	if len(otherPage["records"].([]any)) != 1 || otherPage["routes_cleared_through_ms"] != nil {
		t.Fatal("route clearance crossed the account boundary")
	}
}

func TestFootprintDayInterval(t *testing.T) {
	for _, test := range []struct {
		date  string
		zone  string
		hours int
	}{
		{"2024-03-10", "America/New_York", 23},
		{"2024-11-03", "America/New_York", 25},
		{"2024-03-10", "Asia/Shanghai", 24},
		{"2018-11-03", "America/Sao_Paulo", 24},
		{"2018-11-04", "America/Sao_Paulo", 23},
		{"2011-12-29", "Pacific/Apia", 24},
		{"2011-12-30", "Pacific/Apia", 0},
		{"2024-02-31", "Asia/Shanghai", 0},
		{"2024-03-10", "Local", 0},
		{"2024-03-10", "not/a/zone", 0},
	} {
		t.Run(test.date+"/"+test.zone, func(t *testing.T) {
			start, end, err := (footprintDayQuery{Date: test.date, TimeZone: test.zone}).interval()
			if test.hours == 0 {
				if err == nil {
					t.Fatal("invalid date or zone was accepted")
				}
				return
			}
			if err != nil || end.Sub(start) != time.Duration(test.hours)*time.Hour {
				t.Fatalf("wrong civil-day bounds: %s to %s (%v)", start, end, err)
			}
		})
	}
}
