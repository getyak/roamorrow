package harness

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"math/big"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

const evalBriefDeviceID = "cfed4105-2cd5-4637-82a2-55bee91f6c0f"

func (f *dailyBriefPostgresFixture) schedule(token, localTime string, rev int64, enabled, notify bool, status int) dailybrief.Schedule {
	f.t.Helper()
	return f.putSchedule(token, rev, dailybrief.Settings{
		LocalTime: localTime, TimeZone: "Asia/Shanghai", Destination: "Shanghai · West Bund",
		Enabled: enabled, Notify: notify,
	}, status)
}

func (f *dailyBriefPostgresFixture) putSchedule(token string, rev int64, settings dailybrief.Settings, status int) dailybrief.Schedule {
	f.t.Helper()
	body := f.request(http.MethodPut, "/schedules/"+dailyBriefTestID, token, struct {
		ExpectedRevision int64 `json:"expectedRevision"`
		dailybrief.Settings
	}{rev, settings}, status)
	var schedule dailybrief.Schedule
	if status == http.StatusOK {
		if err := json.Unmarshal([]byte(body), &schedule); err != nil {
			f.t.Fatal(err)
		}
	}
	return schedule
}

func (f *dailyBriefPostgresFixture) assertSchedule(token, localTime string, rev int64, enabled, notify bool, next string) {
	f.t.Helper()
	body := f.request(http.MethodGet, "/schedules", token, nil, http.StatusOK)
	var result struct{ Schedules []dailybrief.Schedule }
	if err := json.Unmarshal([]byte(body), &result); err != nil {
		f.t.Fatal(err)
	}
	if rev == 0 {
		if len(result.Schedules) != 0 {
			f.t.Fatalf("schedules after removal: %+v", result.Schedules)
		}
		return
	}
	if len(result.Schedules) != 1 {
		f.t.Fatalf("schedule readback: %+v", result.Schedules)
	}
	got := result.Schedules[0]
	if got.ID != dailyBriefTestID || got.LocalTime != localTime || got.TimeZone != "Asia/Shanghai" ||
		got.Revision != rev || got.Enabled != enabled || got.Notify != notify ||
		(next == "" && got.NextRunAt != nil) ||
		(next != "" && (got.NextRunAt == nil || got.NextRunAt.Format(time.RFC3339) != next)) {
		f.t.Fatalf("schedule readback: %+v, expected rev=%d enabled=%t notify=%t next=%q", got, rev, enabled, notify, next)
	}
}

func (f *dailyBriefPostgresFixture) reports(token string, count int) []dailybrief.Report {
	f.t.Helper()
	body := f.request(http.MethodGet, "/reports", token, nil, http.StatusOK)
	var result struct{ Reports []dailybrief.Report }
	if err := json.Unmarshal([]byte(body), &result); err != nil || len(result.Reports) != count {
		f.t.Fatalf("report history: got %d, want %d, error=%v", len(result.Reports), count, err)
	}
	return result.Reports
}

func (f *dailyBriefPostgresFixture) generate() {
	f.t.Helper()
	if err := f.h.srv.dailyBrief.generate(context.Background()); err != nil {
		f.t.Fatal(err)
	}
}

func (f *dailyBriefPostgresFixture) deliver() {
	f.t.Helper()
	if err := f.h.srv.dailyBrief.deliver(context.Background()); err != nil {
		f.t.Fatal(err)
	}
}

func (f *dailyBriefPostgresFixture) device(token string, enabled bool) string {
	f.t.Helper()
	deviceToken := f.deviceToken()
	f.request(http.MethodPut, "/devices/"+evalBriefDeviceID, token, map[string]any{
		"token": deviceToken, "environment": "development", "enabled": enabled,
	}, http.StatusNoContent)
	return deviceToken
}

func (f *dailyBriefPostgresFixture) deviceToken() string {
	digest := sha256.Sum256([]byte(f.owner))
	return hex.EncodeToString(digest[:])
}

func (f *dailyBriefPostgresFixture) assertOutbox(owner, reportID, state string, attempts int) {
	f.t.Helper()
	var gotState string
	var gotAttempts int
	err := f.db.QueryRow(`SELECT status, attempt FROM harness.daily_brief_outbox WHERE owner_id=$1 AND report_id=$2`,
		owner, reportID).Scan(&gotState, &gotAttempts)
	if err != nil || gotState != state || gotAttempts != attempts {
		f.t.Fatalf("outbox state=%q attempts=%d error=%v, want %q/%d", gotState, gotAttempts, err, state, attempts)
	}
}

func (f *dailyBriefPostgresFixture) assertNoOutbox(reportID string) {
	f.t.Helper()
	var count int
	if err := f.db.QueryRow("SELECT count(*) FROM harness.daily_brief_outbox WHERE report_id=$1", reportID).Scan(&count); err != nil || count != 0 {
		f.t.Fatalf("delivery intent count=%d, error=%v", count, err)
	}
}

type evalBriefAPNsRequest struct {
	method, path string
	headers      http.Header
	payload      map[string]any
}

func (f *dailyBriefPostgresFixture) attachBriefAPNs(respond func(http.ResponseWriter, *http.Request, evalBriefAPNsRequest, int)) func() []evalBriefAPNsRequest {
	f.t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		f.t.Fatal(err)
	}
	encoded, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		f.t.Fatal(err)
	}
	sender := newBriefAPNs(Config{
		DailyBriefAPNsTeam: "EVALTEAM01", DailyBriefAPNsKeyID: "EVALKEY001",
		DailyBriefAPNsKey: base64.StdEncoding.EncodeToString(encoded), DailyBriefAPNsTopic: "example.roamorrow",
	})
	if sender == nil {
		f.t.Fatal("synthetic APNs credentials did not initialize the sender")
	}

	var mu sync.Mutex
	var requests []evalBriefAPNsRequest
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		event := evalBriefAPNsRequest{method: r.Method, path: r.URL.Path, headers: r.Header.Clone()}
		if err := json.NewDecoder(r.Body).Decode(&event.payload); err != nil {
			f.t.Errorf("APNs request payload: %v", err)
		}
		if !verifyEvalBriefAppleSignature(&key.PublicKey, event.headers.Get("Authorization")) {
			f.t.Error("APNs request is missing a valid synthetic ES256 provider signature")
		}
		mu.Lock()
		requests = append(requests, event)
		attempt := len(requests)
		mu.Unlock()
		respond(w, r, event, attempt)
	}))
	f.t.Cleanup(upstream.Close)
	sender.developmentURL = upstream.URL
	sender.productionURL = upstream.URL
	f.h.srv.dailyBrief.push = sender.send
	return func() []evalBriefAPNsRequest {
		mu.Lock()
		defer mu.Unlock()
		return append([]evalBriefAPNsRequest(nil), requests...)
	}
}

func verifyEvalBriefAppleSignature(key *ecdsa.PublicKey, authorization string) bool {
	value, ok := strings.CutPrefix(authorization, "bearer ")
	parts := strings.Split(value, ".")
	if !ok || len(parts) != 3 {
		return false
	}
	header, headerErr := base64.RawURLEncoding.DecodeString(parts[0])
	claims, claimsErr := base64.RawURLEncoding.DecodeString(parts[1])
	signature, signatureErr := base64.RawURLEncoding.DecodeString(parts[2])
	if headerErr != nil || claimsErr != nil || signatureErr != nil || len(signature) != 64 ||
		!strings.Contains(string(header), `"alg":"ES256"`) || !strings.Contains(string(header), `"kid":"EVALKEY001"`) ||
		!strings.Contains(string(claims), `"iss":"EVALTEAM01"`) {
		return false
	}
	hash := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	return ecdsa.Verify(key, hash[:], new(big.Int).SetBytes(signature[:32]), new(big.Int).SetBytes(signature[32:]))
}

func evalBriefAccept(w http.ResponseWriter, r *http.Request, _ evalBriefAPNsRequest, _ int) {
	w.Header().Set("apns-id", r.Header.Get("apns-id"))
	w.WriteHeader(http.StatusOK)
}

func assertEvalBriefPush(t *testing.T, event evalBriefAPNsRequest, deviceToken, reportID string, expires time.Time) {
	t.Helper()
	expected := map[string]any{
		"aps": map[string]any{
			"alert": map[string]any{"title": "Roamorrow", "loc-key": "dailyBrief.pushReady"},
			"sound": "default",
		},
		"type": "daily_travel_brief", "reportId": reportID,
	}
	id := event.headers.Get("apns-id")
	if actual := event.headers.Get("apns-expiration"); actual != strconv.FormatInt(expires.Unix(), 10) {
		t.Fatalf("APNs expiration=%q, want %d", actual, expires.Unix())
	}
	if !reflect.DeepEqual(event.payload, expected) || event.method != http.MethodPost ||
		event.path != "/3/device/"+deviceToken || event.headers.Get("apns-topic") != "example.roamorrow" ||
		event.headers.Get("apns-push-type") != "alert" || event.headers.Get("apns-priority") != "10" ||
		!dailybrief.ValidID(id) || event.headers.Get("apns-collapse-id") != id {
		t.Fatal("APNs request contained an unexpected recipient, payload or delivery metadata")
	}
}

func TestEvalS05AuthenticatedEditPauseResumeCancelWithoutDuplicate(t *testing.T) {
	f := newDailyBriefPostgresFixture(t)
	owner, other := dailyBriefFixtureToken, dailyBriefOtherToken
	f.schedule(owner, "09:00", 0, true, false, http.StatusOK)
	f.schedule(owner, "10:00", 1, true, false, http.StatusOK)
	f.assertSchedule(owner, "10:00", 2, true, false, "2026-11-29T02:00:00Z")

	f.clock = f.clock.Add(time.Second)
	f.generate()
	f.reports(owner, 0)

	originalBuild := f.h.srv.dailyBrief.build
	f.h.srv.dailyBrief.build = func(ctx context.Context, id, date, zone, destination string, include bool) (json.RawMessage, error) {
		f.schedule(owner, "10:00", 2, false, false, http.StatusOK)
		return originalBuild(ctx, id, date, zone, destination, include)
	}
	f.clock = f.clock.Add(time.Hour)
	if err := f.h.srv.dailyBrief.generate(context.Background()); !errors.Is(err, dailybrief.ErrStale) {
		t.Fatalf("paused in-flight revision completed: %v", err)
	}
	f.h.srv.dailyBrief.build = originalBuild
	f.assertSchedule(owner, "10:00", 3, false, false, "")
	f.reports(owner, 0)

	f.clock = f.clock.Add(time.Minute)
	f.schedule(owner, "10:00", 3, true, false, http.StatusOK)
	f.schedule(other, "10:30", 4, true, false, http.StatusNotFound)
	f.request(http.MethodDelete, "/schedules/"+dailyBriefTestID+"?expectedRevision=4", other, nil, http.StatusNotFound)
	f.schedule(owner, "10:30", 2, true, false, http.StatusConflict)
	f.assertSchedule(owner, "10:00", 4, true, false, "2026-11-30T02:00:00Z")
	f.generate()
	f.reports(owner, 0)

	f.clock = f.clock.AddDate(0, 0, 1).Add(-time.Minute)
	f.generate()
	report := f.reports(owner, 1)[0]
	if report.LocalDate != "2026-11-30" || report.ScheduleID != dailyBriefTestID {
		t.Fatalf("resumed run = %+v", report)
	}
	f.schedule(owner, "11:00", 4, true, false, http.StatusOK)
	f.assertSchedule(owner, "11:00", 5, true, false, "2026-12-01T03:00:00Z")
	f.clock = f.clock.Add(time.Hour)
	f.generate()
	if got := f.reports(owner, 1)[0].ID; got != report.ID {
		t.Fatalf("same local date report changed to %s", got)
	}
	f.request(http.MethodDelete, "/schedules/"+dailyBriefTestID+"?expectedRevision=5", owner, nil, http.StatusNoContent)
	f.assertSchedule(owner, "", 0, false, false, "")
	f.clock = f.clock.AddDate(0, 0, 1)
	f.generate()
	f.reports(owner, 1)
	f.request(http.MethodGet, "/reports/"+report.ID, owner, nil, http.StatusOK)
}

func TestEvalP01ReadableReportPrecedesSignedAPNsDelivery(t *testing.T) {
	f := newDailyBriefPostgresFixture(t)
	requests := f.attachBriefAPNs(func(w http.ResponseWriter, r *http.Request, event evalBriefAPNsRequest, _ int) {
		reportID, _ := event.payload["reportId"].(string)
		// Check through the authenticated API while the upstream HTTP send is in progress.
		ownerResponse := doJSON(t, f.h, http.MethodGet, dailyBriefPath+"/reports/"+reportID, dailyBriefFixtureToken, nil)
		otherResponse := doJSON(t, f.h, http.MethodGet, dailyBriefPath+"/reports/"+reportID, dailyBriefOtherToken, nil)
		var report dailybrief.Report
		err := json.Unmarshal(ownerResponse.Body.Bytes(), &report)
		if ownerResponse.Code != http.StatusOK || otherResponse.Code != http.StatusNotFound || err != nil ||
			report.ID != reportID || report.ScheduleID != dailyBriefTestID || report.LocalDate != "2026-11-29" {
			t.Error("APNs received an unreadable or differently owned report reference")
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		evalBriefAccept(w, r, event, 1)
	})
	f.schedule(dailyBriefFixtureToken, "09:00", 0, true, true, http.StatusOK)
	device := f.device(dailyBriefFixtureToken, true)
	f.generate()
	f.deliver()
	f.reports(dailyBriefFixtureToken, 0)
	f.clock = f.clock.Add(time.Second)
	f.deliver()
	if count := len(requests()); count != 0 {
		t.Fatalf("APNs received %d sends before report generation", count)
	}
	originalBuild := f.h.srv.dailyBrief.build
	f.h.srv.dailyBrief.build = func(ctx context.Context, id, date, zone, destination string, include bool) (json.RawMessage, error) {
		f.deliver()
		if len(requests()) != 0 {
			t.Fatal("APNs delivery began while report construction was still in progress")
		}
		return originalBuild(ctx, id, date, zone, destination, include)
	}
	f.generate()
	f.h.srv.dailyBrief.build = originalBuild
	report := f.reports(dailyBriefFixtureToken, 1)[0]
	f.assertOutbox(f.owner, report.ID, dailybrief.DeliveryPending, 0)
	f.deliver()
	f.generate()
	f.deliver()
	events := requests()
	if len(events) != 1 {
		t.Fatalf("APNs request count=%d", len(events))
	}
	assertEvalBriefPush(t, events[0], device, report.ID, f.clock.Add(dailybrief.LateWindow))
	f.assertOutbox(f.owner, report.ID, dailybrief.DeliveryAccepted, 1)
	var outboxID string
	if err := f.db.QueryRow("SELECT id::text FROM harness.daily_brief_outbox WHERE report_id=$1", report.ID).Scan(&outboxID); err != nil ||
		outboxID != events[0].headers.Get("apns-id") {
		t.Fatalf("APNs acceptance does not correlate with outbox row: %v", err)
	}
}

func TestEvalP02DisabledNotificationStillProducesReadableReports(t *testing.T) {
	f := newDailyBriefPostgresFixture(t)
	requests := f.attachBriefAPNs(evalBriefAccept)
	f.device(dailyBriefFixtureToken, true)
	f.schedule(dailyBriefFixtureToken, "09:00", 0, true, false, http.StatusOK)
	f.assertSchedule(dailyBriefFixtureToken, "09:00", 1, true, false, "2026-11-29T01:00:00Z")
	f.clock = f.clock.Add(time.Second)
	f.generate()
	first := f.reports(dailyBriefFixtureToken, 1)[0]
	f.assertNoOutbox(first.ID)
	f.deliver()

	// The iOS client revokes its registration when system permission becomes denied.
	// The saved schedule still requests notifications and remains enabled.
	f.schedule(dailyBriefFixtureToken, "09:00", 1, true, true, http.StatusOK)
	f.device(dailyBriefFixtureToken, false)
	f.assertSchedule(dailyBriefFixtureToken, "09:00", 2, true, true, "2026-11-30T01:00:00Z")
	f.clock = f.clock.AddDate(0, 0, 1)
	f.generate()
	second := f.reports(dailyBriefFixtureToken, 2)[0]
	f.assertNoOutbox(second.ID)
	f.deliver()
	for _, report := range []dailybrief.Report{first, second} {
		f.request(http.MethodGet, "/reports/"+report.ID, dailyBriefFixtureToken, nil, http.StatusOK)
	}
	if first.ID == second.ID || len(requests()) != 0 {
		t.Fatal("disabling notifications prevented a separate readable report or started APNs delivery")
	}
}

func TestEvalP03DeviceRetirementAccountRebindAndOfflineLease(t *testing.T) {
	t.Run("410 and account rebind", func(t *testing.T) {
		f, _, _ := newEvalBriefFootprintFixture(t)
		zone, err := time.LoadLocation("Asia/Shanghai")
		if err != nil {
			t.Fatal(err)
		}
		due := f.clock.In(zone).Truncate(time.Minute).Add(time.Minute)
		started := time.Date(due.Year(), due.Month(), due.Day(), 16, 40, 0, 0, zone).AddDate(0, 0, -1)
		ended := started.Add(47 * time.Minute)
		const privateDistrict = "Long Museum riverside loop"
		shanghaiVisit := evalBriefVisit("Shanghai", privateDistrict, started, &ended)
		latitude, longitude := 31.1918, 121.4590
		shanghaiVisit.Latitude, shanghaiVisit.Longitude = &latitude, &longitude
		evalBriefUpload(t, f, dailyBriefFixtureToken, shanghaiVisit)
		requests := f.attachBriefAPNs(func(w http.ResponseWriter, r *http.Request, event evalBriefAPNsRequest, attempt int) {
			if attempt == 1 {
				w.WriteHeader(http.StatusGone)
				_, _ = w.Write([]byte(`{"reason":"Unregistered"}`))
				return
			}
			evalBriefAccept(w, r, event, attempt)
		})
		f.putSchedule(dailyBriefFixtureToken, 0, dailybrief.Settings{
			LocalTime: due.Format("15:04"), TimeZone: "Asia/Shanghai", Destination: "Shanghai · West Bund",
			IncludeFootprints: true, Enabled: true, Notify: true,
		}, http.StatusOK)
		device := f.device(dailyBriefFixtureToken, true)
		f.clock = due
		f.generate()
		first := f.reports(dailyBriefFixtureToken, 1)[0]
		var content dailyBriefContent
		if err := json.Unmarshal(first.Content, &content); err != nil || len(content.Yesterday.Visits) != 1 ||
			content.Yesterday.Visits[0].District != privateDistrict {
			t.Fatalf("authenticated report omitted the synthetic private footprint: %v", err)
		}
		f.deliver()
		f.deliver()
		f.assertOutbox(f.owner, first.ID, dailybrief.DeliveryFailed, 1)
		f.clock = f.clock.AddDate(0, 0, 1)
		f.generate()
		second := f.reports(dailyBriefFixtureToken, 2)[0]
		f.assertNoOutbox(second.ID)
		f.deliver()
		if len(requests()) != 1 {
			t.Fatal("retired token received a later notification")
		}

		f.device(dailyBriefFixtureToken, true)
		f.clock = f.clock.AddDate(0, 0, 1)
		f.generate()
		third := f.reports(dailyBriefFixtureToken, 3)[0]
		f.assertOutbox(f.owner, third.ID, dailybrief.DeliveryPending, 0)
		f.device(dailyBriefOtherToken, true)
		f.device(dailyBriefFixtureToken, false) // A delayed owner revocation must leave the new account bound.
		f.deliver()
		f.assertOutbox(f.owner, third.ID, dailybrief.DeliverySkipped, 0)
		f.request(http.MethodGet, "/reports/"+first.ID, dailyBriefOtherToken, nil, http.StatusNotFound)
		f.request(http.MethodGet, "/reports/"+third.ID, dailyBriefOtherToken, nil, http.StatusNotFound)
		f.request(http.MethodGet, "/reports/"+third.ID, dailyBriefFixtureToken, nil, http.StatusOK)

		f.schedule(dailyBriefOtherToken, f.clock.Add(time.Minute).Format("15:04"), 0, true, true, http.StatusOK)
		f.clock = f.clock.Add(time.Minute)
		f.generate()
		other := f.reports(dailyBriefOtherToken, 1)[0]
		f.deliver()
		f.assertOutbox(f.other, other.ID, dailybrief.DeliveryAccepted, 1)
		f.request(http.MethodGet, "/reports/"+other.ID, dailyBriefFixtureToken, nil, http.StatusNotFound)
		events := requests()
		if len(events) != 2 {
			t.Fatalf("APNs request count after rebind = %d", len(events))
		}
		assertEvalBriefPush(t, events[0], device, first.ID, due.Add(dailybrief.LateWindow))
		assertEvalBriefPush(t, events[1], device, other.ID, f.clock.Add(dailybrief.LateWindow))
	})

	t.Run("late 410 cannot remove replacement binding", func(t *testing.T) {
		f := newDailyBriefPostgresFixture(t)
		device := f.deviceToken()
		requests := f.attachBriefAPNs(func(w http.ResponseWriter, r *http.Request, event evalBriefAPNsRequest, attempt int) {
			if attempt > 1 {
				evalBriefAccept(w, r, event, attempt)
				return
			}
			body := map[string]any{"token": device, "environment": "development", "enabled": true}
			for _, account := range []string{dailyBriefOtherToken, dailyBriefFixtureToken} {
				change := doJSON(t, f.h, http.MethodPut, dailyBriefPath+"/devices/"+evalBriefDeviceID, account, body)
				if change.Code != http.StatusNoContent {
					t.Errorf("replace binding during APNs request: status=%d", change.Code)
				}
			}
			w.WriteHeader(http.StatusGone)
		})
		f.schedule(dailyBriefFixtureToken, "09:00", 0, true, true, http.StatusOK)
		f.device(dailyBriefFixtureToken, true)
		f.clock = f.clock.Add(time.Second)
		f.generate()
		first := f.reports(dailyBriefFixtureToken, 1)[0]
		f.deliver()
		f.assertOutbox(f.owner, first.ID, dailybrief.DeliveryFailed, 1)

		f.clock = f.clock.AddDate(0, 0, 1)
		f.generate()
		f.deliver()
		report := f.reports(dailyBriefFixtureToken, 2)[0]
		events := requests()
		if len(events) != 2 {
			t.Fatalf("late 410 retired the replacement binding, sends=%d", len(events))
		}
		assertEvalBriefPush(t, events[1], device, report.ID, f.clock.Add(dailybrief.LateWindow))
	})

	t.Run("offline expiry and renewal", func(t *testing.T) {
		f := newDailyBriefPostgresFixture(t)
		requests := f.attachBriefAPNs(evalBriefAccept)
		f.schedule(dailyBriefFixtureToken, "09:00", 0, true, true, http.StatusOK)
		device := f.device(dailyBriefFixtureToken, true)
		f.clock = f.clock.Add(time.Second)
		f.generate()
		f.deliver()
		f.clock = f.clock.Add(time.Minute)
		f.device(dailyBriefFixtureToken, true)
		leaseExpires := f.clock.Add(48 * time.Hour)

		// Two scheduled days later the report is still eligible only because the lease renewed.
		f.clock = leaseExpires.Add(-time.Minute)
		f.generate()
		f.deliver()
		report := f.reports(dailyBriefFixtureToken, 2)[0]
		events := requests()
		if len(events) != 2 {
			t.Fatalf("renewed installation delivery count=%d", len(events))
		}
		assertEvalBriefPush(t, events[1], device, report.ID, leaseExpires)

		// Revocation after offline sign-out never reaches the server. The lease still expires.
		f.schedule(dailyBriefFixtureToken, "09:01", 1, true, true, http.StatusOK)
		f.clock = leaseExpires.AddDate(0, 0, 1)
		f.generate()
		afterExpiry := f.reports(dailyBriefFixtureToken, 3)[0]
		f.assertNoOutbox(afterExpiry.ID)
		f.deliver()
		f.request(http.MethodGet, "/reports/"+report.ID, dailyBriefOtherToken, nil, http.StatusNotFound)
		if count := len(requests()); count != 2 {
			t.Fatalf("stale binding received %d sends after expiration", count-2)
		}
	})
}

func TestEvalP04ActualSenderRetriesOnlyDefiniteFailure(t *testing.T) {
	for _, scenario := range []struct {
		name       string
		interrupt  bool
		expire     bool
		firstState string
		finalState string
		sends      int
	}{
		{name: "connection lost after request", interrupt: true, firstState: dailybrief.DeliveryUnknown, finalState: dailybrief.DeliveryUnknown, sends: 1},
		{name: "503 followed by accepted retry", firstState: dailybrief.DeliveryPending, finalState: dailybrief.DeliveryAccepted, sends: 2},
		{name: "503 followed by expiry", expire: true, firstState: dailybrief.DeliveryPending, finalState: dailybrief.DeliverySkipped, sends: 1},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			f := newDailyBriefPostgresFixture(t)
			requests := f.attachBriefAPNs(func(w http.ResponseWriter, r *http.Request, event evalBriefAPNsRequest, attempt int) {
				if attempt > 1 {
					evalBriefAccept(w, r, event, attempt)
					return
				}
				if !scenario.interrupt {
					w.WriteHeader(http.StatusServiceUnavailable)
					return
				}
				conn, _, err := http.NewResponseController(w).Hijack()
				if err != nil {
					t.Errorf("interrupt synthetic APNs response: %v", err)
					return
				}
				_ = conn.Close()
			})
			f.schedule(dailyBriefFixtureToken, "09:00", 0, true, true, http.StatusOK)
			device := f.device(dailyBriefFixtureToken, true)
			f.clock = f.clock.Add(time.Second)
			f.generate()
			report := f.reports(dailyBriefFixtureToken, 1)[0]
			expires := f.clock.Add(dailybrief.LateWindow)
			f.deliver()
			f.assertOutbox(f.owner, report.ID, scenario.firstState, 1)

			f.clock = f.clock.Add(2*time.Minute - time.Second)
			f.deliver()
			if count := len(requests()); count != 1 {
				t.Fatalf("APNs attempted delivery before retry deadline: %d", count)
			}
			if scenario.expire {
				f.clock = expires
			} else {
				f.clock = f.clock.Add(time.Second)
			}
			f.deliver()
			f.deliver()
			f.assertOutbox(f.owner, report.ID, scenario.finalState, scenario.sends)
			f.request(http.MethodGet, "/reports/"+report.ID, dailyBriefFixtureToken, nil, http.StatusOK)
			events := requests()
			if len(events) != scenario.sends {
				t.Fatalf("APNs requests=%d expected=%d", len(events), scenario.sends)
			}
			for _, event := range events {
				assertEvalBriefPush(t, event, device, report.ID, expires)
				if event.headers.Get("apns-id") != events[0].headers.Get("apns-id") {
					t.Fatal("definite retry changed the original delivery ID")
				}
			}
		})
	}
}

func TestCompanionCheckAppleEnvironmentKeys(t *testing.T) {
	makeKey := func() (*ecdsa.PublicKey, string) {
		k, e := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if e != nil {
			t.Fatal(e)
		}
		raw, e := x509.MarshalPKCS8PrivateKey(k)
		if e != nil {
			t.Fatal(e)
		}
		return &k.PublicKey, base64.StdEncoding.EncodeToString(raw)
	}
	prod, p := makeKey()
	dev, d := makeKey()
	cfg := Config{DailyBriefAPNsTeam: "EVALTEAM01", DailyBriefAPNsTopic: "example.roamorrow", DailyBriefAPNsKeyID: "EVALKEY001", DailyBriefAPNsKey: p, DailyBriefAPNsSandboxKeyID: "EVALKEY001"}
	if newBriefAPNs(cfg) != nil {
		t.Fatal("partial sandbox pair enabled")
	}
	cfg.DailyBriefAPNsSandboxKey = d
	sender := newBriefAPNs(cfg)
	if sender == nil {
		t.Fatal("could not initialize APNs")
	}
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		key := prod
		if strings.HasPrefix(r.URL.Path, "/dev/") {
			key = dev
		}
		if !verifyEvalBriefAppleSignature(key, r.Header.Get("Authorization")) {
			t.Error("wrong APNs credential")
		}
		w.WriteHeader(200)
	}))
	defer ts.Close()
	sender.developmentURL = ts.URL + "/dev"
	sender.productionURL = ts.URL + "/prod"
	for _, env := range []string{"development", "production", "development"} {
		if sender.sendCheck(context.Background(), dailybrief.Delivery{Environment: env, Token: "aaaa"}).state != dailybrief.DeliveryAccepted {
			t.Fatal(env)
		}
	}
}
