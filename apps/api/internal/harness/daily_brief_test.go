package harness

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

const dailyBriefPath = "/v1/agent/daily-brief"
const dailyBriefTestID = "12345678-1234-4123-8123-123456789abc"

type testDailyBriefStore struct {
	dailyBriefPersistence
	scheduleOwner string
	scheduleCount int
	delivery      *dailybrief.Delivery
	deliveryState string
	deliveryRetry *time.Time
}

func (s *testDailyBriefStore) SaveSchedule(_ context.Context, owner, id string, revision int64, settings dailybrief.Settings, _ time.Time) (dailybrief.Schedule, error) {
	s.scheduleOwner = owner
	s.scheduleCount++
	return dailybrief.Schedule{ID: id, Settings: settings, Revision: revision + 1}, nil
}

func (s *testDailyBriefStore) ClaimDelivery(context.Context, time.Time, time.Duration) (*dailybrief.Delivery, error) {
	delivery := s.delivery
	s.delivery = nil
	return delivery, nil
}

func (s *testDailyBriefStore) DeliveryActive(context.Context, dailybrief.Delivery, time.Time) (bool, error) {
	return true, nil
}

func (s *testDailyBriefStore) FinishDelivery(_ context.Context, _ dailybrief.Delivery, status string, _ time.Time, retry *time.Time) error {
	s.deliveryState = status
	s.deliveryRetry = retry
	return nil
}

func TestDailyBriefS01ScheduleRequiresVerifiedOwnerAndExplicitSettings(t *testing.T) {
	h := newTestHarness(t)
	h.auth("test-token", "verified-owner", "test@example.test")
	store := &testDailyBriefStore{}
	h.srv.dailyBrief = &dailyBriefService{store: store, now: time.Now}
	body := map[string]any{
		"expectedRevision": 0, "localTime": "09:00", "timeZone": "Asia/Shanghai",
		"destination": "上海", "includeFootprints": true, "notify": false, "enabled": true,
	}
	path := dailyBriefPath + "/schedules/" + dailyBriefTestID
	if got := doJSON(t, h, http.MethodPut, path, "", body).Code; got != 401 {
		t.Fatalf("unauthorized status = %d", got)
	}
	body["ownerId"] = "other-owner"
	if got := doJSON(t, h, http.MethodPut, path, "test-token", body).Code; got != 400 {
		t.Fatalf("spoofed owner status = %d", got)
	}
	delete(body, "ownerId")
	delete(body, "includeFootprints")
	if got := doJSON(t, h, http.MethodPut, path, "test-token", body).Code; got != 400 {
		t.Fatalf("omitted consent status = %d", got)
	}
	body["includeFootprints"] = true
	if store.scheduleCount != 0 {
		t.Fatal("a rejected request created a schedule")
	}
	response := doJSON(t, h, http.MethodPut, path, "test-token", body)
	if response.Code != 200 || response.Header().Get("Cache-Control") != "no-store" || store.scheduleOwner != "verified-owner" {
		t.Fatalf("schedule: status=%d cache=%q owner=%q body=%s", response.Code, response.Header().Get("Cache-Control"), store.scheduleOwner, response.Body)
	}
}

func TestDailyBriefP04UnknownDeliveryIsNotRetried(t *testing.T) {
	now := time.Now()
	store := &testDailyBriefStore{delivery: &dailybrief.Delivery{ExpiresAt: now.Add(time.Hour)}}
	service := dailyBriefService{
		store: store,
		now:   func() time.Time { return now },
		push: func(context.Context, dailybrief.Delivery) briefPushOutcome {
			return briefPushOutcome{state: dailybrief.DeliveryUnknown}
		},
	}
	if err := service.deliver(context.Background()); err != nil {
		t.Fatal(err)
	}
	if store.deliveryState != dailybrief.DeliveryUnknown {
		t.Fatalf("delivery state = %q", store.deliveryState)
	}
}

func TestDailyBriefP04KnownRetryStopsAtDeliveryExpiry(t *testing.T) {
	now := time.Date(2026, 11, 29, 1, 0, 0, 0, time.UTC)
	for _, test := range []struct {
		name, state string
		expiresIn   time.Duration
		wantRetry   bool
	}{
		{"within window", dailybrief.DeliveryPending, 3 * time.Minute, true},
		{"outside window", dailybrief.DeliveryFailed, 2 * time.Minute, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			store := &testDailyBriefStore{delivery: &dailybrief.Delivery{Attempt: 1, ExpiresAt: now.Add(test.expiresIn)}}
			service := dailyBriefService{
				store: store,
				now:   func() time.Time { return now },
				push: func(context.Context, dailybrief.Delivery) briefPushOutcome {
					return briefPushOutcome{state: dailybrief.DeliveryPending}
				},
			}
			if err := service.deliver(context.Background()); err != nil {
				t.Fatal(err)
			}
			if store.deliveryState != test.state || (store.deliveryRetry != nil) != test.wantRetry {
				t.Fatalf("delivery state=%s retry=%v", store.deliveryState, store.deliveryRetry)
			}
			if test.wantRetry && !store.deliveryRetry.Equal(now.Add(2*time.Minute)) {
				t.Fatalf("retry=%v", store.deliveryRetry)
			}
		})
	}
}

func TestDailyBriefP01APNsPayloadContainsOnlyReportLinkAndGenericAlert(t *testing.T) {
	var result map[string]json.RawMessage
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("apns-push-type") != "alert" || r.Header.Get("apns-id") != dailyBriefTestID {
			t.Errorf("headers = %v", r.Header)
		}
		if err := json.NewDecoder(r.Body).Decode(&result); err != nil {
			t.Error(err)
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer server.Close()
	sender := briefAPNs{
		client: server.Client(), developmentURL: server.URL,
		topic:         "example.roamorrow",
		providerToken: func() (string, error) { return "synthetic-token", nil },
	}
	resultStatus := sender.send(context.Background(), dailybrief.Delivery{
		ID: dailyBriefTestID, Token: "synthetic-device", Environment: "development",
		ReportID: "report-reference", ExpiresAt: time.Now().Add(time.Hour),
	})
	if resultStatus.state != dailybrief.DeliveryAccepted || len(result) != 3 ||
		string(result["type"]) != `"daily_travel_brief"` || string(result["reportId"]) != `"report-reference"` ||
		!json.Valid(result["aps"]) || !strings.Contains(string(result["aps"]), "dailyBrief.pushReady") {
		t.Fatalf("status=%s payload=%v", resultStatus.state, result)
	}
}
