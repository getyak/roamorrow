package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type dailyBriefCafeFunc func(context.Context, string) ([]dailyBriefCafe, error)

func (f dailyBriefCafeFunc) FindDailyBriefCafes(ctx context.Context, destination string) ([]dailyBriefCafe, error) {
	return f(ctx, destination)
}

type dailyBriefRankFunc func(context.Context, dailyBriefRankingInput) (string, error)

func (f dailyBriefRankFunc) RankDailyBrief(ctx context.Context, input dailyBriefRankingInput) (string, error) {
	return f(ctx, input)
}

func TestDailyBriefB01ProjectsOnlyAuthorizedYesterdaySummary(t *testing.T) {
	cutoff := time.Date(2026, 11, 29, 1, 0, 0, 0, time.UTC)
	arrival := cutoff.Add(-7 * time.Hour)
	departure := cutoff.Add(-time.Hour)
	input := dailyBriefRequest{
		localDate: "2026-11-29", timeZone: "Asia/Shanghai", destination: "Kyoto",
		includeFootprints: true, cutoff: cutoff,
	}
	read := func(_ context.Context, query footprintDayQuery, _, _ time.Time) (dailyBriefFootprintEvidence, error) {
		if query.Date != "2026-11-28" || query.TimeZone != "Asia/Shanghai" ||
			query.receivedThrough == nil || !query.receivedThrough.Equal(cutoff) {
			t.Fatalf("incorrect footprint query: %+v", query)
		}
		return dailyBriefFootprintEvidence{visits: []footprintDayVisit{{
			Arrival: arrival, Departure: &departure, City: "Osaka", District: "Kita",
			TimeQuality: "estimated", Label: "Private stop", Coordinates: &[2]float64{135.5, 34.7},
		}}}, nil
	}
	cafes := dailyBriefCafeFunc(func(_ context.Context, destination string) ([]dailyBriefCafe, error) {
		if destination != "Kyoto" {
			t.Fatalf("search used %q instead of the selected destination", destination)
		}
		return []dailyBriefCafe{{ID: "osm:node:11", Name: "Fixture Coffee", Source: "OpenStreetMap contributors"}}, nil
	})
	content, err := composeDailyBrief(context.Background(), input, read, cafes, nil)
	if err != nil {
		t.Fatal(err)
	}
	if content.Yesterday.Date != "2026-11-28" || content.Yesterday.Coverage != "unknown" ||
		len(content.Yesterday.Visits) != 0 {
		t.Fatalf("outside-day visits included: %+v", content.Yesterday)
	}

	// A midnight-overlap uses the yesterday boundary in the schedule's time zone.
	arrival = time.Date(2026, 11, 28, 15, 30, 0, 0, time.UTC)
	content, err = composeDailyBrief(context.Background(), input, read, cafes, nil)
	if err != nil {
		t.Fatal(err)
	}
	windowEnd := time.Date(2026, 11, 28, 16, 0, 0, 0, time.UTC)
	if content.Yesterday.Coverage != "partial" || len(content.Yesterday.Visits) != 1 ||
		!content.Yesterday.Visits[0].EndedAt.Equal(windowEnd) || !content.Yesterday.Visits[0].OverlapsDayEnd ||
		len(content.Cafes) != 1 || len(content.Suggestions) != 2 {
		t.Fatalf("wrong projected report: %+v", content)
	}
	raw, _ := json.Marshal(content)
	if strings.Contains(string(raw), "Private stop") || strings.Contains(string(raw), "135.5") {
		t.Fatalf("private source fields escaped projection: %s", raw)
	}
}

func TestDailyBriefB02SeparatesNoDataAndOptOut(t *testing.T) {
	input := dailyBriefRequest{
		localDate: "2026-03-09", timeZone: "America/New_York",
		cutoff: time.Date(2026, 3, 9, 13, 0, 0, 0, time.UTC),
	}
	readCount := 0
	read := func(_ context.Context, _ footprintDayQuery, start, end time.Time) (dailyBriefFootprintEvidence, error) {
		readCount++
		if end.Sub(start) != 23*time.Hour {
			t.Fatalf("incorrect DST window %v %v", start, end)
		}
		return dailyBriefFootprintEvidence{}, nil
	}
	content, err := composeDailyBrief(context.Background(), input, read, nil, nil)
	if err != nil || readCount != 0 || !reflect.DeepEqual(content.Missing, []string{"footprints_opt_out", "destination_not_selected"}) {
		t.Fatalf("opt-out was not isolated: %+v (%v)", content, err)
	}
	input.includeFootprints = true
	content, err = composeDailyBrief(context.Background(), input, read, nil, nil)
	if err != nil || readCount != 1 || content.Yesterday.Visits == nil ||
		content.Yesterday.Coverage != "unknown" || content.Yesterday.Source != "" || content.Yesterday.ObservedThrough != nil ||
		!reflect.DeepEqual(content.Missing, []string{"footprints_no_server_evidence", "destination_not_selected"}) {
		t.Fatalf("empty sync was overstated: %+v (%v)", content, err)
	}
}

func TestDailyBriefB03B05ProviderAndRankCannotInventVenue(t *testing.T) {
	input := dailyBriefRequest{localDate: "2026-11-29", timeZone: "UTC", destination: "Kyoto", cutoff: time.Now()}
	cafes := dailyBriefCafeFunc(func(context.Context, string) ([]dailyBriefCafe, error) {
		return []dailyBriefCafe{
			{ID: "one", Name: "First fixture", Source: "OpenStreetMap contributors"},
			{ID: "two", Name: "Second fixture", Source: "OpenStreetMap contributors"},
		}, nil
	})
	ranker := dailyBriefRankFunc(func(_ context.Context, facts dailyBriefRankingInput) (string, error) {
		if facts.Destination != "Kyoto" || facts.VisitCount != 0 || len(facts.Cafes) != 2 ||
			facts.FootprintCoverage != "unknown" {
			t.Fatalf("wrong ranking scope: %+v", facts)
		}
		return "two", nil
	})
	content, err := composeDailyBrief(context.Background(), input, nil, cafes, ranker)
	if err != nil || len(content.Cafes) != 1 || content.Cafes[0].ID != "two" || len(content.Suggestions) != 2 {
		t.Fatalf("wrong rank result: %+v (%v)", content, err)
	}
	invalidRank := dailyBriefRankFunc(func(context.Context, dailyBriefRankingInput) (string, error) {
		return "made-up-id", nil
	})
	content, err = composeDailyBrief(context.Background(), input, nil, cafes, invalidRank)
	if err != nil || len(content.Cafes) != 1 || content.Cafes[0].ID != "one" {
		t.Fatalf("unsupported model choice polluted output: %+v (%v)", content, err)
	}
	offline := dailyBriefCafeFunc(func(context.Context, string) ([]dailyBriefCafe, error) {
		return nil, errors.New("provider timeout")
	})
	content, err = composeDailyBrief(context.Background(), input, nil, offline, nil)
	if err != nil || content.Cafes == nil || len(content.Cafes) != 0 || len(content.Suggestions) != 1 ||
		!reflect.DeepEqual(content.Missing, []string{"footprints_opt_out", "cafe_provider_unavailable"}) {
		t.Fatalf("provider error failed to retain partial brief: %+v (%v)", content, err)
	}
}

func TestDailyBriefB04CanceledRunCannotReturnAReport(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	source := dailyBriefCafeFunc(func(context.Context, string) ([]dailyBriefCafe, error) {
		cancel()
		return []dailyBriefCafe{{ID: "one", Name: "Late fixture"}, {ID: "two", Name: "Other fixture"}}, nil
	})
	ranker := dailyBriefRankFunc(func(context.Context, dailyBriefRankingInput) (string, error) {
		t.Fatal("canceled run started a rank request")
		return "", nil
	})
	server := &Server{now: time.Now, dailyBriefCafes: source, dailyBriefRanker: ranker}
	report, err := server.buildDailyBrief(ctx, nil, "fixture-owner", "2026-11-29", "UTC", "Kyoto", false)
	if !errors.Is(err, context.Canceled) || len(report) != 0 {
		t.Fatalf("canceled run returned a report: %s (%v)", report, err)
	}
}

func TestDailyBriefB01PostgresDaySnapshotUsesOwnerAndCutoff(t *testing.T) {
	dsn := os.Getenv("FOOTPRINTS_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("requires a dedicated PostgreSQL database with footprint migrations")
	}
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal("cannot open dedicated database")
	}
	defer db.Close()
	const owner = "94370615-0c45-419f-9b15-5ee87de6c09d"
	const other = "ee7cb9e1-16b5-4be1-bd00-fea108589c80"
	defer func() {
		if _, err := db.Exec("DELETE FROM harness.footprints WHERE user_id IN ($1,$2)", owner, other); err != nil {
			t.Error("could not clean up fixture rows")
		}
	}()
	cutoff := time.Date(2026, 11, 29, 1, 0, 0, 0, time.UTC)
	capturedAt := time.Date(2026, 11, 28, 2, 0, 0, 0, time.UTC)
	for _, fixture := range []struct {
		owner, id, city string
		receivedAt      time.Time
	}{
		{owner, "4555d81d-70e5-4776-97c2-74903108c7b1", "Admitted", cutoff},
		{owner, "595c4114-4bb4-462f-b66b-5c27fc59a818", "Late", cutoff.Add(time.Second)},
		{other, "38dd657a-0e1f-4249-bfaa-431a985af8b4", "Other owner", cutoff},
	} {
		payload, _ := json.Marshal(map[string]any{
			"city": fixture.city, "label": "private label", "longitude": 123.123, "latitude": 46.2,
			"end": capturedAt.Add(time.Hour).UnixMilli(),
		})
		_, err = db.Exec(`INSERT INTO harness.footprints (user_id, id, kind, captured_at, version, received_at, payload, change_id)
			VALUES ($1,$2,'visit',$3,1,$4,$5::jsonb,nextval('harness.footprint_change_seq')) ON CONFLICT DO NOTHING`,
			fixture.owner, fixture.id, capturedAt, fixture.receivedAt, string(payload))
		if err != nil {
			t.Fatal("could not insert fixture visits")
		}
	}
	server := &Server{now: func() time.Time { return cutoff }}
	raw, err := server.buildDailyBrief(context.Background(), db, owner, "2026-11-29", "Asia/Shanghai", "", true)
	var result dailyBriefContent
	if err != nil || json.Unmarshal(raw, &result) != nil || len(result.Yesterday.Visits) != 1 ||
		result.Yesterday.Visits[0].City != "Admitted" ||
		strings.Contains(string(raw), "123.123") || strings.Contains(string(raw), "private label") {
		t.Fatalf("snapshot crossed owner, cutoff, or field scope: %s (%v)", raw, err)
	}
}

func TestDailyBriefOverpassB03ReturnsAttributedPlacesFromOneBoundary(t *testing.T) {
	responses := []string{
		`{"elements":[
			{"type":"area","id":36000123},
			{"type":"node","id":27,"tags":{"amenity":"cafe","name":"Fixture Coffee","addr:street":"Example Street","addr:housenumber":"27"}},
			{"type":"node","id":27,"tags":{"amenity":"cafe","name":"Duplicate Coffee"}},
			{"type":"way","id":31,"tags":{"amenity":"cafe","name":"Second Cafe"}},
			{"type":"relation","id":38,"tags":{"amenity":"cafe","name":"Third Cafe"}},
			{"type":"node","id":45,"tags":{"amenity":"cafe","name":"Fourth Cafe"}}
		]}`,
		`{"elements":[{"type":"area","id":36000123},{"type":"area","id":36000456},{"type":"node","id":31,"tags":{"amenity":"cafe","name":"Wrong city"}}]}`,
	}
	var next atomic.Uint32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		err := r.ParseForm()
		query := r.FormValue("data")
		if err != nil || r.Method != http.MethodPost || !strings.Contains(query, `["name"="Kyoto"]`) {
			t.Errorf("unexpected provider query: method=%s body=%s error=%v", r.Method, query, err)
		}
		index := int(next.Add(1)) - 1
		if index >= len(responses) {
			t.Error("extra provider query")
			http.Error(w, "extra call", http.StatusBadRequest)
			return
		}
		w.Write([]byte(responses[index]))
	}))
	defer server.Close()
	provider := &dailyBriefOverpass{endpoint: server.URL, client: server.Client()}
	places, err := provider.FindDailyBriefCafes(context.Background(), "Kyoto")
	if err != nil || len(places) != 3 || places[0].ID != "osm:node:27" ||
		places[0].Source != "OpenStreetMap contributors" || places[0].Address != "27 Example Street" ||
		places[0].MapsURL != "https://www.openstreetmap.org/node/27" ||
		places[1].ID != "osm:way:31" || places[2].ID != "osm:relation:38" {
		t.Fatalf("wrong attributed result: %+v (%v)", places, err)
	}
	places, err = provider.FindDailyBriefCafes(context.Background(), "Kyoto")
	if !errors.Is(err, errDailyBriefAreaAmbiguous) || len(places) != 0 {
		t.Fatalf("ambiguous city returned a venue: %+v (%v)", places, err)
	}
	if _, err := provider.FindDailyBriefCafes(context.Background(), `Kyoto"]; (node(1);`); !errors.Is(err, errDailyBriefAreaNotFound) {
		t.Fatalf("argument outside public destination shape reached provider: %v", err)
	}
}

func TestDailyBriefOverpassFallbackOnlyUsesCoveredCitiesDuringAnOutage(t *testing.T) {
	var primaryResponse atomic.Value
	primary := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(primaryResponse.Load().(string)))
	}))
	defer primary.Close()
	var fallbackCalls atomic.Uint32
	fallback := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fallbackCalls.Add(1)
		if !strings.Contains(r.FormValue("data"), `["name"="Thun"]`) {
			t.Error("fallback did not query the configured public city")
		}
		_, _ = w.Write([]byte(`{"elements":[{"type":"area","id":36000123},{"type":"node","id":27,"tags":{"amenity":"cafe","name":"Fallback Café"}}]}`))
	}))
	defer fallback.Close()
	provider := newDailyBriefCafeSource(primary.URL, fallback.URL, "Thun").(*dailyBriefCafeFallback)
	provider.primary.(*dailyBriefOverpass).client = primary.Client()
	provider.fallback.(*dailyBriefOverpass).client = fallback.Client()

	ctx := context.Background()
	primaryResponse.Store(`<html>Overpass runtime error</html>`)
	cafes, err := provider.FindDailyBriefCafes(ctx, "thun")
	if err != nil || len(cafes) != 1 || cafes[0].ID != "osm:node:27" {
		t.Fatalf("expected attributed regional result: %+v (%v)", cafes, err)
	}
	if _, err := provider.FindDailyBriefCafes(ctx, "Kyoto"); !errors.Is(err, errDailyBriefOverpass) {
		t.Fatalf("expected original error outside regional coverage: %v", err)
	}
	primaryResponse.Store(`{"elements":[{"type":"area","id":36000123},{"type":"area","id":36000456}]}`)
	if _, err := provider.FindDailyBriefCafes(ctx, "Thun"); !errors.Is(err, errDailyBriefAreaAmbiguous) {
		t.Fatalf("expected primary ambiguity to stay authoritative: %v", err)
	}
	primaryResponse.Store(`{"elements":[{"type":"area","id":36000123},{"type":"node","id":31,"tags":{"amenity":"cafe","name":"Primary Café"}}]}`)
	cafes, err = provider.FindDailyBriefCafes(ctx, "Thun")
	if err != nil || len(cafes) != 1 || cafes[0].ID != "osm:node:31" || fallbackCalls.Load() != 1 {
		t.Fatalf("healthy source should stay primary: %+v (%v), regional calls: %d", cafes, err, fallbackCalls.Load())
	}
}

func TestDailyBriefB03OverpassCandidatesReachConfiguredWorker(t *testing.T) {
	overpass := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"elements":[
			{"type":"area","id":36000123},
			{"type":"node","id":27,"tags":{"amenity":"cafe","name":"First fixture"}},
			{"type":"way","id":31,"tags":{"amenity":"cafe","name":"Selected fixture"}}
		]}`))
	}))
	defer overpass.Close()
	const fixtureToken = "local-daily-brief-worker-fixture-token"
	var calls atomic.Uint32
	worker := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		calls.Add(1)
		if req.Method != http.MethodPost || req.URL.Path != "/v1/brief-suggestions" ||
			req.Header.Get("Authorization") != "Bearer "+fixtureToken {
			t.Error("wrong ranking worker route or authorization")
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		var input dailyBriefRankingInput
		if err := json.NewDecoder(req.Body).Decode(&input); err != nil || input.Destination != "Kyoto" ||
			len(input.Cafes) != 2 || input.Cafes[0].ID != "osm:node:27" || input.Cafes[1].ID != "osm:way:31" ||
			input.Cafes[1].AttributionURL != "https://www.openstreetmap.org/copyright" {
			t.Errorf("worker did not receive two attributable provider candidates: %+v (%v)", input, err)
			http.Error(w, "bad ranking input", http.StatusBadRequest)
			return
		}
		_, _ = w.Write([]byte(`{"cafeId":"osm:way:31"}`))
	}))
	defer worker.Close()
	s := &Server{
		now:              time.Now,
		dailyBriefCafes:  &dailyBriefOverpass{endpoint: overpass.URL, client: overpass.Client()},
		dailyBriefRanker: newDailyBriefWorker(worker.URL, fixtureToken),
	}
	raw, err := s.buildDailyBrief(context.Background(), nil, "fixture-owner", "2026-11-29", "UTC", "Kyoto", false)
	var content dailyBriefContent
	if err != nil || json.Unmarshal(raw, &content) != nil || calls.Load() != 1 || len(content.Cafes) != 1 ||
		content.Cafes[0].ID != "osm:way:31" || len(content.Suggestions) != 2 ||
		!strings.Contains(content.Suggestions[1].Text, "Selected fixture") {
		t.Fatalf("expected one worker-selected cafe in report: %s (%v)", raw, err)
	}
}
