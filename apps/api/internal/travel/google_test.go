package travel

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func googleFixture(t *testing.T, handler http.HandlerFunc) *GoogleCalendarProvider {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	p := NewGoogleCalendarProvider(func(ctx context.Context, owner string, write bool) (CalendarCredential, error) {
		if owner != "verified-owner" {
			return CalendarCredential{}, ErrPermissionRequired
		}
		return CalendarCredential{AccessToken: "test-token", GrantRevision: "17", CheckScope: func(context.Context) error { return nil }}, nil
	}, nil)
	p.baseURL = server.URL
	p.client.Transport = server.Client().Transport
	return p
}

func TestAvailabilityReturnsOnlyMergedBusyWindowsForVerifiedOwner(t *testing.T) {
	const body = `{"range":{"start":"2026-12-03T08:00:00+08:00","end":"2026-12-03T20:00:00+08:00","timezone":"Asia/Singapore"}}`
	provider := googleFixture(t, func(w http.ResponseWriter, r *http.Request) {
		var input struct {
			TimeMin   string `json:"timeMin"`
			TimeMax   string `json:"timeMax"`
			TimeZone  string `json:"timeZone"`
			Expansion int    `json:"calendarExpansionMax"`
			Items     []struct {
				ID string `json:"id"`
			} `json:"items"`
		}
		if err := json.NewDecoder(r.Body).Decode(&input); err != nil {
			t.Error(err)
		}
		if r.Method != http.MethodPost || r.URL.Path != "/freeBusy" || r.Header.Get("Authorization") != "Bearer test-token" ||
			input.TimeMin != "2026-12-03T08:00:00+08:00" || input.TimeMax != "2026-12-03T20:00:00+08:00" || input.TimeZone != "Asia/Singapore" ||
			input.Expansion != 1 || len(input.Items) != 1 || input.Items[0].ID != "primary" {
			t.Error("query did not use the authenticated primary calendar and requested time range")
		}
		fmt.Fprint(w, `{"timeMin":"2026-12-03T00:00:00Z","timeMax":"2026-12-03T12:00:00Z","calendars":{"hidden-owner@example.invalid":{"busy":[
		{"start":"2026-12-03T04:00:00Z","end":"2026-12-03T05:00:00Z","summary":"Private meeting title"},
		{"start":"2026-12-02T23:00:00Z","end":"2026-12-03T01:00:00Z","eventId":"hidden-event-id"},
		{"start":"2026-12-03T01:00:00Z","end":"2026-12-03T02:00:00Z","location":"Private office"},
		{"start":"2026-12-03T04:30:00Z","end":"2026-12-03T06:00:00Z"}
		]}}}`)
	})
	var tokenChecks, deliveryChecks int
	provider.token = func(_ context.Context, owner string, write bool) (CalendarCredential, error) {
		tokenChecks++
		if owner != "verified-owner" || write {
			return CalendarCredential{}, ErrPermissionRequired
		}
		return CalendarCredential{AccessToken: "test-token", GrantRevision: "17", CheckScope: func(context.Context) error {
			deliveryChecks++
			return nil
		}}, nil
	}
	service := NewService(nil)
	service.SetCalendarProvider(provider)
	handler := NewHTTP(service, nil)
	w := httptest.NewRecorder()
	request := httptest.NewRequest(http.MethodPost, "/v1/travel/calendar/availability", strings.NewReader(body))
	serveOwner(handler, w, request, "verified-owner")
	var result CalendarAvailability
	if err := json.Unmarshal(w.Body.Bytes(), &result); err != nil || w.Code != http.StatusOK || tokenChecks != 1 || deliveryChecks != 2 {
		t.Fatalf("expected availability and a delivery-time authorization check: status=%d admission=%d delivery=%d body=%s", w.Code, tokenChecks, deliveryChecks, w.Body)
	}
	want := []BusyWindow{{Start: "2026-12-03T00:00:00Z", End: "2026-12-03T02:00:00Z"}, {Start: "2026-12-03T04:00:00Z", End: "2026-12-03T06:00:00Z"}}
	if !slices.Equal(want, result.Busy) || result.QueriedRange.Timezone != "Asia/Singapore" || result.GrantRevision != "17" {
		t.Fatalf("wrong merged intervals: %+v", result)
	}
	for _, private := range []string{"hidden-owner", "Private meeting", "hidden-event-id", "Private office"} {
		if strings.Contains(w.Body.String(), private) {
			t.Fatalf("provider metadata escaped projection: %q", private)
		}
	}
	forged := httptest.NewRequest(http.MethodPost, "/v1/travel/calendar/availability", strings.NewReader(body[:len(body)-1]+`,"calendarRef":"unrelated-calendar"}`))
	denied := httptest.NewRecorder()
	serveOwner(handler, denied, forged, "verified-owner")
	if denied.Code != http.StatusBadRequest || tokenChecks != 1 {
		t.Fatalf("caller-selected calendars must fail before a provider request: status=%d checks=%d", denied.Code, tokenChecks)
	}
	current := httptest.NewRecorder()
	serveOwner(handler, current, httptest.NewRequest(http.MethodGet, "/v1/travel/calendar/availability-revision", nil), "verified-owner")
	var revision map[string]string
	if err := json.Unmarshal(current.Body.Bytes(), &revision); err != nil || current.Code != http.StatusOK || len(revision) != 1 || revision["grantRevision"] != result.GrantRevision {
		t.Fatalf("the host-only receipt check exceeded its scope: %d %s", current.Code, current.Body)
	}
}

func TestGoogleAvailabilityDoesNotReportUnknownCalendarsAsFree(t *testing.T) {
	const times = `{"timeMin":"2026-12-03T00:00:00Z","timeMax":"2026-12-04T00:00:00Z",`
	window := CalendarRange{Start: "2026-12-03T00:00:00Z", End: "2026-12-04T00:00:00Z", Timezone: "UTC"}
	for _, body := range []string{
		times + `"calendars":{}}`,
		times + `"calendars":{"primary":{"busy":[],"errors":[{"reason":"internalError"}]}}}`,
		times + `"calendars":{"primary":{"busy":null}}}`,
		times + `"calendars":{"primary":{"busy":[{"start":"2026-12-03T03:00:00Z","end":"2026-12-03T01:00:00Z"}]}}}`,
	} {
		p := googleFixture(t, func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, body) })
		if _, err := p.Availability(context.Background(), "verified-owner", window); !errors.Is(err, ErrUnavailable) {
			t.Fatalf("an incomplete interval response must be unavailable: %s, err=%v", body, err)
		}
	}
	provider := googleFixture(t, func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprint(w, times+`"calendars":{"primary":{"busy":[]}}}`)
	})
	available, err := provider.Availability(context.Background(), "verified-owner", window)
	if err != nil || available.Busy == nil || len(available.Busy) != 0 {
		t.Fatalf("the verified empty calendar should be free: %+v %v", available, err)
	}
	var checks int
	provider.token = func(_ context.Context, _ string, _ bool) (CalendarCredential, error) {
		return CalendarCredential{AccessToken: "test-token", GrantRevision: "17", CheckScope: func(context.Context) error {
			checks++
			if checks == 2 {
				return ErrPermissionRequired
			}
			return nil
		}}, nil
	}
	if _, err = provider.Availability(context.Background(), "verified-owner", window); !errors.Is(err, ErrPermissionRequired) {
		t.Fatalf("a rotated connection must discard the old response: %v", err)
	}
}

func TestGoogleA32BoundedListReportsPartialAndRedactsDetails(t *testing.T) {
	p := googleFixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer test-token" || r.URL.Query().Get("maxResults") != "20" || r.URL.Query().Get("timeMin") != "2026-11-02T00:00:00Z" {
			t.Fatal("wrong authorized bounded query")
		}
		fmt.Fprint(w, `{"timeZone":"Asia/Tokyo","nextPageToken":"more","items":[{"id":"private-event","etag":"v1","summary":"Private medical appointment","start":{"dateTime":"2026-11-02T09:00:00Z","timeZone":"Asia/Tokyo"},"end":{"dateTime":"2026-11-02T10:00:00Z","timeZone":"Asia/Tokyo"}}]}`)
	})
	page, err := p.List(context.Background(), "verified-owner", "primary", CalendarRange{Start: "2026-11-02T00:00:00Z", End: "2026-11-03T00:00:00Z", Timezone: "Asia/Tokyo"})
	if err != nil || !page.HasMore || page.Coverage.Kind != "partial" || len(page.Events) != 1 || page.Events[0].Title != "" {
		t.Fatalf("calendar coverage/details wrong: %+v %v", page, err)
	}
}

func TestGoogleA34PatchUsesProviderETag(t *testing.T) {
	p := googleFixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "PATCH" || r.Header.Get("If-Match") != "original-etag" || r.URL.Query().Get("sendUpdates") != "none" {
			t.Fatal("conditional non-notifying patch missing")
		}
		w.WriteHeader(412)
	})
	_, err := p.Update(context.Background(), "verified-owner", "primary", CalendarEvent{ID: "event-id", Title: "Visit", Start: "2026-11-02T09:00:00Z", End: "2026-11-02T10:00:00Z", Timezone: "Asia/Tokyo"}, "original-etag")
	if !errors.Is(err, ErrVersionConflict) {
		t.Fatalf("provider conflict hidden: %v", err)
	}
}

func TestGoogleA41NeverFollowsCredentialBearingRedirect(t *testing.T) {
	var leaked atomic.Int32
	destination := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { leaked.Add(1); w.WriteHeader(200) }))
	defer destination.Close()
	p := googleFixture(t, func(w http.ResponseWriter, r *http.Request) { http.Redirect(w, r, destination.URL, 302) })
	_, err := p.Read(context.Background(), "verified-owner", "primary", "event-id")
	if err == nil || leaked.Load() != 0 {
		t.Fatal("Google access token followed a redirect")
	}
}

func TestGoogleA42AllDayBusyWindowsStayLocalDates(t *testing.T) {
	p := googleFixture(t, func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{"timeZone":"America/New_York","items":[{"id":"day","etag":"v1","start":{"date":"2026-11-02"},"end":{"date":"2026-11-03"}}]}`)
	})
	page, err := p.List(context.Background(), "verified-owner", "primary", CalendarRange{Start: "2026-11-02T00:00:00Z", End: "2026-11-04T00:00:00Z", Timezone: "America/New_York"})
	if err != nil || !page.Events[0].AllDay || page.Events[0].Start != "2026-11-02" || page.Events[0].End != "2026-11-03" {
		t.Fatalf("all-day date shifted: %+v %v", page, err)
	}
}

func TestGoogleA33CreatedEventIsVerifiedThroughRealAdapterReadback(t *testing.T) {
	var saved googleEvent
	var writes int
	p := googleFixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			writes++
			if json.NewDecoder(r.Body).Decode(&saved) != nil {
				t.Fatal("invalid Google request")
			}
			saved.ETag = "v1"
		}
		_ = json.NewEncoder(w).Encode(saved)
	})
	s, _ := testService()
	s.calendar = p
	proposal, err := s.PreviewCalendar(context.Background(), "verified-owner", calendarFixture(), "preview")
	if err != nil {
		t.Fatal(err)
	}
	op, err := s.ConfirmCalendar(context.Background(), "verified-owner", ConfirmRequest{ProposalID: proposal.ID, Digest: proposal.Digest, IdempotencyKey: "confirm"})
	if err != nil || op.State != "succeeded" || op.ReadbackStatus != "verified" || writes != 1 {
		t.Fatalf("real HTTP adapter could not verify its own create: %+v %v", op, err)
	}
}

func TestGoogleCalendarCreateTimeoutReconcilesSameEventWithoutRetryingWrite(t *testing.T) {
	var mu sync.Mutex
	events := map[string]googleEvent{}
	writes := 0
	p := googleFixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			var event googleEvent
			if json.NewDecoder(r.Body).Decode(&event) != nil || event.ID == "" {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			event.ETag = "calendar-readback-v1"
			mu.Lock()
			events[event.ID] = event
			writes++
			mu.Unlock()
			<-r.Context().Done()
			return
		}
		mu.Lock()
		event, found := events[path.Base(r.URL.Path)]
		mu.Unlock()
		if !found {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		_ = json.NewEncoder(w).Encode(event)
	})
	p.client.Timeout = 300 * time.Millisecond
	s, _ := testService()
	s.calendar = p
	ctx := context.Background()
	const owner = "verified-owner"
	proposal := previewTestCalendar(t, s, owner, calendarFixture(), "preview")
	request := ConfirmRequest{ProposalID: proposal.ID, Digest: proposal.Digest, IdempotencyKey: "confirm"}
	first, err := s.ConfirmCalendar(ctx, owner, request)
	if err != nil || first.State != "uncertain" || first.ReadbackStatus != "pending" {
		t.Fatalf("confirmation before readback: %+v %v", first, err)
	}
	retry, err := s.ConfirmCalendar(ctx, owner, request)
	if err != nil || retry.ID != first.ID || retry.State != "uncertain" {
		t.Fatalf("retry changed the uncertain operation: %+v %v", retry, err)
	}
	p.client.Timeout = 5 * time.Second
	recovered, err := s.Reconcile(ctx, owner, first.ID)
	if err != nil || recovered.ID != first.ID || recovered.State != "succeeded" ||
		recovered.ReadbackStatus != "verified" || len(recovered.Items) != 1 ||
		recovered.Items[0].ErrorCode != "" || recovered.Items[0].ProviderVersion != "calendar-readback-v1" {
		t.Fatalf("recovery did not replace the timeout with a verified receipt: %+v %v", recovered, err)
	}
	stored, err := s.GetOperation(ctx, owner, first.ID)
	if err != nil || stored.State != "succeeded" || len(stored.Items) != 1 || stored.Items[0].ErrorCode != "" {
		t.Fatalf("stored receipt still reports a failure: %+v %v", stored, err)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(events) != 1 || writes != 1 || events[recovered.Items[0].EventRef].ID == "" {
		t.Fatalf("expected one provider write and event, got %d writes and %d events", writes, len(events))
	}
}

func TestGoogleCancelledTombstoneWithoutETag(t *testing.T) {
	p := googleFixture(t, func(w http.ResponseWriter, r *http.Request) { fmt.Fprint(w, `{"id":"gone","status":"cancelled"}`) })
	_, err := p.Read(context.Background(), "verified-owner", "primary", "gone")
	if !errors.Is(err, ErrNotFound) {
		t.Fatalf("tombstone: %v", err)
	}
}
func TestGoogleDeleteRecoversFromCancelledTombstone(t *testing.T) {
	var saved googleEvent
	deleted := false
	p := googleFixture(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodPost:
			_ = json.NewDecoder(r.Body).Decode(&saved)
			saved.ETag = "v1"
		case http.MethodDelete:
			deleted = true
			w.WriteHeader(http.StatusNoContent)
			return
		}
		if deleted {
			_ = json.NewEncoder(w).Encode(googleEvent{ID: saved.ID, Status: "cancelled"})
			return
		}
		_ = json.NewEncoder(w).Encode(saved)
	})
	s, store := testService()
	s.calendar = p
	input := calendarFixture()
	confirmTestCalendar(t, s, "verified-owner", previewTestCalendar(t, s, "verified-owner", input, "create"), "create")
	input.Changes[0].Action = "delete"
	proposal := previewTestCalendar(t, s, "verified-owner", input, "delete")
	// Lose the deletion response receipt, then recover through the HTTP tombstone.
	original := p.client.Transport
	p.client.Transport = roundTripCalendarFunc(func(r *http.Request) (*http.Response, error) {
		resp, err := original.RoundTrip(r)
		if r.Method == http.MethodDelete {
			store.fail = true
		}
		return resp, err
	})
	op, err := s.ConfirmCalendar(context.Background(), "verified-owner", ConfirmRequest{ProposalID: proposal.ID, Digest: proposal.Digest, IdempotencyKey: "delete"})
	if err != nil || op.State != "uncertain" {
		t.Fatalf("receipt: %s %v", op.State, err)
	}
	store.fail = false
	op, err = s.Reconcile(context.Background(), "verified-owner", op.ID)
	if err != nil || op.State != "succeeded" {
		t.Fatalf("delete recovery: %s %v", op.State, err)
	}
}

type roundTripCalendarFunc func(*http.Request) (*http.Response, error)

func (f roundTripCalendarFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }
