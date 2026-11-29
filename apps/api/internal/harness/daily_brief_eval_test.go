package harness

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

const evalBriefZone = "Asia/Tokyo"

func evalBriefUUID() string {
	var id [16]byte
	_, _ = rand.Read(id[:])
	id[6] = (id[6] & 0x0f) | 0x40
	id[8] = (id[8] & 0x3f) | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", id[:4], id[4:6], id[6:8], id[8:10], id[10:])
}

func newEvalBriefFootprintFixture(t *testing.T) (*dailyBriefPostgresFixture, time.Time, time.Time) {
	t.Helper()
	f := newDailyBriefPostgresFixture(t)
	f.owner, f.other = evalBriefUUID(), evalBriefUUID()
	f.h.auth(dailyBriefFixtureToken, f.owner, "brief-owner@example.test")
	f.h.auth(dailyBriefOtherToken, f.other, "brief-other@example.test")
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		for _, owner := range []string{f.owner, f.other} {
			tx, err := f.db.BeginTx(ctx, nil)
			if err != nil {
				t.Errorf("begin fixture cleanup: %v", err)
				continue
			}
			err = dailybrief.ClearOwner(ctx, tx, owner, time.Now())
			if err == nil {
				_, err = tx.ExecContext(ctx, "DELETE FROM harness.daily_brief_privacy WHERE owner_id=$1", owner)
			}
			if err == nil {
				_, err = tx.ExecContext(ctx, "DELETE FROM harness.footprints WHERE user_id=$1", owner)
			}
			if err == nil {
				_, err = tx.ExecContext(ctx, "DELETE FROM harness.footprint_day_receipt_transitions WHERE user_id=$1", owner)
			}
			if err == nil {
				_, err = tx.ExecContext(ctx, "DELETE FROM harness.account_deletion_requests WHERE user_id=$1", owner)
			}
			if err == nil {
				err = tx.Commit()
			}
			_ = tx.Rollback()
			if err != nil {
				t.Errorf("could not clean synthetic footprint owner: %v", err)
			}
		}
	})
	var dbNow time.Time
	if err := f.db.QueryRow("SELECT clock_timestamp()").Scan(&dbNow); err != nil {
		t.Fatal(err)
	}
	// Capture with a deterministic offset from the real receipt clock without
	// tying the fixture to the month in which the suite runs.
	f.clock = dbNow.Add(time.Minute)
	zone, err := time.LoadLocation(evalBriefZone)
	if err != nil {
		t.Fatal(err)
	}
	today := f.clock.In(zone)
	end := time.Date(today.Year(), today.Month(), today.Day(), 0, 0, 0, 0, zone)
	return f, end.AddDate(0, 0, -1).UTC(), end.UTC()
}

func evalBriefFootprintRequest(t *testing.T, f *dailyBriefPostgresFixture, token, method, path string, data any, status int) {
	t.Helper()
	w := doJSON(t, f.h, method, "/v1/footprints/"+path, token, data)
	if w.Code != status {
		t.Fatalf("%s footprints %s = %d, want %d (%s)", method, path, w.Code, status, w.Body)
	}
}

func evalBriefVisit(city, district string, arrival time.Time, departure *time.Time) footprint {
	latitude, longitude, accuracy := 34.703, 135.495, 19.0
	entry := footprint{
		ID: evalBriefUUID(), Kind: "visit", At: arrival.UnixMilli(), Version: 1, Accuracy: &accuracy,
		City: city, District: district, Latitude: &latitude, Longitude: &longitude, Label: "Synthetic private visit",
	}
	if departure != nil {
		end := departure.UnixMilli()
		entry.End = &end
	}
	return entry
}

func evalBriefUpload(t *testing.T, f *dailyBriefPostgresFixture, token string, visits ...footprint) {
	t.Helper()
	evalBriefFootprintRequest(t, f, token, http.MethodPost, "sync", map[string]any{"records": visits}, http.StatusOK)
}

func evalBriefDayReceipt(t *testing.T, f *dailyBriefPostgresFixture, token, device, date, state string, observedAt time.Time, status int) {
	t.Helper()
	evalBriefFootprintRequest(t, f, token, http.MethodPost, "day-receipt", map[string]any{
		"device_id": device, "date": date, "time_zone": evalBriefZone, "state": state, "observed_at_ms": observedAt.UnixMilli(),
	}, status)
}

func evalBriefManual(t *testing.T, f *dailyBriefPostgresFixture, destination string, useFootprints bool) (dailybrief.Report, dailyBriefContent) {
	t.Helper()
	raw := f.request(http.MethodPost, "/reports", dailyBriefFixtureToken, map[string]any{
		"requestId": evalBriefUUID(), "timeZone": evalBriefZone, "destination": destination, "includeFootprints": useFootprints,
	}, http.StatusOK)
	var report dailybrief.Report
	var content dailyBriefContent
	if json.Unmarshal([]byte(raw), &report) != nil || report.ID == "" || json.Unmarshal(report.Content, &content) != nil {
		t.Fatalf("invalid report response: %s", raw)
	}
	return report, content
}

func TestEvalB01B03ManualBriefReadbackUsesChosenDestination(t *testing.T) {
	f, start, _ := newEvalBriefFootprintFixture(t)
	arrival, departure := start.Add(9*time.Hour+20*time.Minute), start.Add(10*time.Hour+35*time.Minute)
	evalBriefUpload(t, f, dailyBriefFixtureToken, evalBriefVisit("Osaka", "Kita", arrival, &departure))
	evalBriefUpload(t, f, dailyBriefOtherToken, evalBriefVisit("Nagoya", "Naka", arrival, &departure))

	// The owner's older choice of Nara is already in the real database.
	f.h.srv.dailyBriefCafes = nil
	evalBriefManual(t, f, "Nara", false)

	var providerCalls, rankerCalls atomic.Uint32
	providerServer := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		providerCalls.Add(1)
		err := r.ParseForm()
		query := r.FormValue("data")
		if err != nil || r.Method != http.MethodPost || r.URL.Path != "/api/interpreter" ||
			!strings.Contains(query, "area[\"boundary\"=\"administrative\"][\"name\"=\"Kyoto\"];") ||
			!strings.Contains(query, "nwr[\"amenity\"=\"cafe\"][\"name\"](area.destination)") ||
			strings.Contains(query, "Osaka") || strings.Contains(query, "Nara") {
			t.Errorf("provider request did not use only the explicit Kyoto area: %s (%v)", query, err)
			http.Error(w, "incorrect area", http.StatusBadRequest)
			return
		}
		_, _ = io.WriteString(w, `{"version":0.6,"generator":"Overpass API fixture","elements":[
			{"type":"area","id":3624745212},
			{"type":"node","id":916300101,"tags":{"amenity":"cafe","name":"Synthetic Kamo Coffee"}},
			{"type":"way","id":916300102,"tags":{"amenity":"cafe","name":"Synthetic Higashiyama Coffee","addr:housenumber":"8","addr:street":"Kiyomizu-dori"}}
		]}`)
	}))
	t.Cleanup(providerServer.Close)
	provider := newDailyBriefCafeProvider(providerServer.URL + "/api/interpreter").(*dailyBriefOverpass)
	provider.client = providerServer.Client()
	f.h.srv.dailyBriefCafes = provider

	const token = "daily-brief-synthetic-ranker-local-token"
	rankingServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rankerCalls.Add(1)
		raw, err := io.ReadAll(r.Body)
		var input dailyBriefRankingInput
		if err != nil || json.Unmarshal(raw, &input) != nil || r.Method != http.MethodPost ||
			r.URL.Path != "/v1/brief-suggestions" || r.Header.Get("Authorization") != "Bearer "+token ||
			input.Destination != "Kyoto" || input.TimeZone != evalBriefZone ||
			input.FootprintCoverage != "partial" || input.VisitCount != 1 || len(input.Cafes) != 2 ||
			input.Cafes[0].ID != "osm:node:916300101" || input.Cafes[1].ID != "osm:way:916300102" ||
			strings.Contains(string(raw), "Osaka") || strings.Contains(string(raw), "Kita") ||
			strings.Contains(string(raw), "135.495") || strings.Contains(string(raw), "Synthetic private visit") {
			t.Errorf("wrong projected input to authenticated ranking endpoint: %s (%v)", raw, err)
			http.Error(w, "incorrect ranking inputs", http.StatusBadRequest)
			return
		}
		_, _ = io.WriteString(w, `{"cafeId":"osm:way:916300102"}`)
	}))
	t.Cleanup(rankingServer.Close)
	f.h.srv.dailyBriefRanker = newDailyBriefWorker(rankingServer.URL, token)

	report, body := evalBriefManual(t, f, "Kyoto", true)
	if report.Destination != "Kyoto" || report.TimeZone != evalBriefZone || body.Yesterday.Date != start.Add(12*time.Hour).Format(time.DateOnly) ||
		body.Yesterday.Coverage != "partial" || len(body.Yesterday.Visits) != 1 || body.Yesterday.Visits[0].City != "Osaka" ||
		!body.Yesterday.Visits[0].StartedAt.Equal(arrival) || body.Yesterday.Visits[0].EndedAt == nil ||
		!body.Yesterday.Visits[0].EndedAt.Equal(departure) ||
		len(body.Suggestions) != 2 || body.Suggestions[0].Source != "chosen_destination" ||
		body.Suggestions[0].Text != "Plan today's outing around Kyoto." ||
		len(body.Cafes) != 1 {
		t.Fatalf("manual report did not contain the right yesterday, today, and café sections: %s", report.Content)
	}
	cafe := body.Cafes[0]
	if cafe.ID != "osm:way:916300102" || cafe.Address != "8 Kiyomizu-dori" ||
		cafe.MapsURL != "https://www.openstreetmap.org/way/916300102" ||
		cafe.Source != "OpenStreetMap contributors" || cafe.AttributionURL != "https://www.openstreetmap.org/copyright" {
		t.Fatalf("persistable café is not the attributed provider candidate: %+v", cafe)
	}
	raw := f.request(http.MethodGet, "/reports/"+report.ID, dailyBriefFixtureToken, nil, http.StatusOK)
	var saved dailybrief.Report
	if json.Unmarshal([]byte(raw), &saved) != nil || saved.ID != report.ID || string(saved.Content) != string(report.Content) {
		t.Fatalf("report did not read back with the same identity and facts: %s", raw)
	}
	if strings.Contains(raw, "Synthetic private visit") || strings.Contains(raw, "135.495") {
		t.Fatal("private visit fields leaked into the report")
	}
	f.request(http.MethodGet, "/reports/"+report.ID, dailyBriefOtherToken, nil, http.StatusNotFound)

	_, missingDestination := evalBriefManual(t, f, "", true)
	if len(missingDestination.Yesterday.Visits) != 1 || missingDestination.Yesterday.Visits[0].City != "Osaka" ||
		len(missingDestination.Suggestions) != 0 || len(missingDestination.Cafes) != 0 ||
		!slices.Contains(missingDestination.Missing, "destination_not_selected") ||
		providerCalls.Load() != 1 || rankerCalls.Load() != 1 {
		t.Fatalf("missing destination reused an earlier selection or discarded yesterday: %+v", missingDestination)
	}
}

func TestEvalB02PartialUnknownUnsyncedEmptyAndRevoked(t *testing.T) {
	f, start, end := newEvalBriefFootprintFixture(t)
	report, unknown := evalBriefManual(t, f, "", true)
	assert := func(content dailyBriefContent, coverage string, count int, reasons ...string) {
		t.Helper()
		if content.Yesterday.Coverage != coverage || len(content.Yesterday.Visits) != count ||
			!slices.Equal(content.Missing, append(reasons, "destination_not_selected")) {
			t.Fatalf("coverage does not match the admitted evidence: %+v", content)
		}
	}
	assert(unknown, "unknown", 0, "footprints_no_server_evidence")
	if unknown.Yesterday.Source != "" || unknown.Yesterday.ObservedThrough != nil {
		t.Fatalf("no-evidence day reported an observed receipt: %+v", unknown.Yesterday)
	}

	device := evalBriefUUID()
	date := start.Add(12 * time.Hour).Format(time.DateOnly)
	receipt := func(token, id, day, state string, observedAt time.Time, status int) {
		t.Helper()
		evalBriefDayReceipt(t, f, token, id, day, state, observedAt, status)
	}
	receipt(dailyBriefOtherToken, device, date, "synced", end.Add(time.Millisecond), http.StatusNoContent)
	receipt(dailyBriefFixtureToken, device, start.Add(-12*time.Hour).Format(time.DateOnly), "synced", end.Add(time.Millisecond), http.StatusNoContent)
	_, noForeignEvidence := evalBriefManual(t, f, "", true)
	assert(noForeignEvidence, "unknown", 0, "footprints_no_server_evidence")
	receipt(dailyBriefFixtureToken, device, date, "synced", end.Add(-time.Millisecond), http.StatusBadRequest)
	receipt(dailyBriefFixtureToken, device, date, "pending", end.Add(time.Millisecond), http.StatusNoContent)
	_, pending := evalBriefManual(t, f, "", true)
	assert(pending, "unknown", 0, "footprints_sync_pending")
	receipt(dailyBriefFixtureToken, device, date, "synced", end.Add(2*time.Millisecond), http.StatusNoContent)
	receipt(dailyBriefFixtureToken, device, date, "pending", end.Add(time.Millisecond), http.StatusNoContent)
	if _, err := f.db.Exec(`UPDATE harness.footprint_day_receipt_transitions
		SET received_at=$1 WHERE user_id=$2 AND device_id=$3 AND day_end=$4 AND state='synced'`,
		f.clock.Add(time.Second), f.owner, device, end); err != nil {
		t.Fatal(err)
	}
	_, beforeSameDeviceSynced := evalBriefManual(t, f, "", true)
	assert(beforeSameDeviceSynced, "unknown", 0, "footprints_sync_pending")
	if _, err := f.db.Exec(`UPDATE harness.footprint_day_receipt_transitions
		SET received_at=$1 WHERE user_id=$2 AND device_id=$3 AND day_end=$4 AND state='synced'`,
		f.clock.Add(-time.Millisecond), f.owner, device, end); err != nil {
		t.Fatal(err)
	}
	_, empty := evalBriefManual(t, f, "", true)
	assert(empty, "unknown", 0, "footprints_synced_empty")
	if empty.Yesterday.Source != "synced_footprints" || empty.Yesterday.ObservedThrough == nil {
		t.Fatalf("acknowledged device journal lacked source or receipt timestamp: %+v", empty.Yesterday)
	}
	secondDevice := evalBriefUUID()
	receipt(dailyBriefFixtureToken, secondDevice, date, "pending", end.Add(3*time.Millisecond), http.StatusNoContent)
	_, pendingOtherDevice := evalBriefManual(t, f, "", true)
	assert(pendingOtherDevice, "unknown", 0, "footprints_sync_pending")
	if _, err := f.db.Exec(`UPDATE harness.footprint_day_receipt_transitions
		SET received_at=$1 WHERE user_id=$2 AND device_id=$3`, f.clock.Add(time.Second), f.owner, secondDevice); err != nil {
		t.Fatal(err)
	}
	_, beforeReceiptCutoff := evalBriefManual(t, f, "", true)
	assert(beforeReceiptCutoff, "unknown", 0, "footprints_synced_empty")

	left := start.Add(40 * time.Minute)
	evalBriefUpload(t, f, dailyBriefFixtureToken,
		evalBriefVisit("Osaka", "Kita", start.Add(-30*time.Minute), &left),
		evalBriefVisit("Osaka", "Naniwa", start.Add(14*time.Hour+10*time.Minute), nil),
	)
	receipt(dailyBriefFixtureToken, device, date, "pending", end.Add(3*time.Millisecond), http.StatusNoContent)
	partialReport, partial := evalBriefManual(t, f, "", true)
	assert(partial, "partial", 2, "footprints_coverage_partial", "footprints_sync_pending")
	first, second := partial.Yesterday.Visits[0], partial.Yesterday.Visits[1]
	if !first.OverlapsDayStart || !first.StartedAt.Equal(start) || first.EndedAt == nil || !first.EndedAt.Equal(left) ||
		!second.StartedAt.Equal(start.Add(14*time.Hour+10*time.Minute)) || second.EndedAt != nil {
		t.Fatalf("partial intervals lost the gap or inferred an end: %+v", partial.Yesterday.Visits)
	}

	evalBriefFootprintRequest(t, f, dailyBriefFixtureToken, http.MethodDelete, "history", nil, http.StatusOK)
	f.request(http.MethodGet, "/reports/"+report.ID, dailyBriefFixtureToken, nil, http.StatusNotFound)
	f.request(http.MethodGet, "/reports/"+partialReport.ID, dailyBriefFixtureToken, nil, http.StatusNotFound)
	_, noConsent := evalBriefManual(t, f, "", false)
	assert(noConsent, "unknown", 0, "footprints_opt_out")
	_, freshConsent := evalBriefManual(t, f, "", true)
	assert(freshConsent, "unknown", 0, "footprints_no_server_evidence")
	receipt(dailyBriefFixtureToken, device, date, "synced", end.Add(4*time.Millisecond), http.StatusNoContent)
	deletion := doJSON(t, f.h, http.MethodPost, "/v1/harness/account/deletion", dailyBriefFixtureToken, nil)
	if deletion.Code != http.StatusAccepted {
		t.Fatalf("request account deletion = %d (%s)", deletion.Code, deletion.Body)
	}
	var storedRows int
	if err := f.db.QueryRow(`SELECT count(*) FROM harness.footprint_day_receipt_transitions WHERE user_id=$1`, f.owner).Scan(&storedRows); err != nil || storedRows != 0 {
		t.Fatalf("account deletion retained %d day receipts: %v", storedRows, err)
	}
	receipt(dailyBriefFixtureToken, device, date, "synced", end.Add(5*time.Millisecond), http.StatusForbidden)
	if f.h.model.calls != 0 {
		t.Fatal("server-only brief asked the interactive agent for device evidence")
	}
}

func TestEvalB02PrunesAgedReceiptsAndBoundsDeviceTransitions(t *testing.T) {
	f, start, end := newEvalBriefFootprintFixture(t)
	device := evalBriefUUID()
	agedStart, agedEnd := start.AddDate(0, 0, -8), end.AddDate(0, 0, -8)
	if _, err := f.db.Exec(`INSERT INTO harness.footprint_day_receipt_transitions
		(user_id,device_id,day_start,day_end,state,observed_at,observed_through)
		VALUES ($1,$2,$3,$4,'synced',$4,$4)`, f.owner, device, agedStart, agedEnd); err != nil {
		t.Fatal(err)
	}
	date := start.Add(12 * time.Hour).Format(time.DateOnly)
	for index := 1; index <= 66; index++ {
		state := "pending"
		if index%2 == 0 {
			state = "synced"
		}
		evalBriefDayReceipt(t, f, dailyBriefFixtureToken, device, date, state, end.Add(time.Duration(index)*time.Millisecond), http.StatusNoContent)
	}
	// This newer synced heartbeat should preserve the first synced receipt time
	// but make an older pending event ineligible to rewrite its state.
	evalBriefDayReceipt(t, f, dailyBriefFixtureToken, device, date, "synced", end.Add(68*time.Millisecond), http.StatusNoContent)
	evalBriefDayReceipt(t, f, dailyBriefFixtureToken, device, date, "pending", end.Add(67*time.Millisecond), http.StatusNoContent)
	var count int
	var first, last, latestObserved time.Time
	if err := f.db.QueryRow(`SELECT count(*),min(observed_at),max(observed_at),max(observed_through)
		FROM harness.footprint_day_receipt_transitions WHERE user_id=$1 AND device_id=$2`, f.owner, device).
		Scan(&count, &first, &last, &latestObserved); err != nil {
		t.Fatal(err)
	}
	if count != 64 || !first.Equal(end.Add(3*time.Millisecond)) ||
		!last.Equal(end.Add(66*time.Millisecond)) || !latestObserved.Equal(end.Add(68*time.Millisecond)) {
		t.Fatalf("receipt history did not preserve the bounded transition sequence: count=%d first=%s last=%s latest=%s",
			count, first, last, latestObserved)
	}
}
