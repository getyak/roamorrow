package travel

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestCalendarCoordinationFirstCommonSlot(t *testing.T) {
	window := CalendarRange{
		Start: "2026-12-07T09:00:00+08:00", End: "2026-12-07T11:00:00+08:00", Timezone: "Asia/Singapore",
	}
	now := time.Date(2026, 12, 7, 1, 0, 0, 0, time.UTC)
	a := []BusyWindow{{Start: "2026-12-07T01:00:00Z", End: "2026-12-07T01:45:00.2Z"}}
	b := []BusyWindow{{Start: "2026-12-07T02:15:01Z", End: "2026-12-07T03:00:00Z"}}
	result, err := firstCommonSlot(window, now, a, b)
	if err != nil || result == nil || *result != (BusyWindow{Start: "2026-12-07T01:45:01Z", End: "2026-12-07T02:15:01Z"}) {
		t.Fatalf("expected one exactly 30 minute gap on provider-safe seconds; got %+v %v", result, err)
	}
	if result, err := firstCommonSlot(window, now.Add(2*time.Hour), a, b); err != nil || result != nil {
		t.Fatalf("past calendar window returned a slot: %+v %v", result, err)
	}
	if _, err := firstCommonSlot(window, now, a, []BusyWindow{{Start: "invalid", End: b[0].End}}); !errors.Is(err, ErrUnavailable) {
		t.Fatal("malformed provider coverage was treated as free")
	}
}

func TestPostgresCalendarCoordination(t *testing.T) {
	store := isolatedPostgres(t)
	for _, file := range []string{"0007_account_deletion_requests.sql", "0014_calendar_coordination.sql"} {
		ddl, err := os.ReadFile(filepath.Join("../../migrations/harness", file))
		if err != nil {
			t.Fatal(err)
		}
		for range 2 {
			if _, err := store.db.Exec(string(ddl)); err != nil {
				t.Fatal(err)
			}
		}
	}
	for _, scenario := range []string{"both_booked", "one_side_failure", "revoked", "calendar_changed", "peer_busy_before_first",
		"authorization_renewed", "validation_interrupted", "pending_grant_changed", "revoked_during_validation", "peer_event_removed",
		"approval_expires_at_transport"} {
		t.Run(scenario, func(t *testing.T) {
			testCoordinationJourney(t, store, scenario)
		})
	}
}

// A live request is judged by the clock that wrote its expiry. A host whose
// clock trails the database must not lose an active coordination, and its
// recoverable approval with it, when it opens another request.
func TestPostgresCoordinationCleanupFollowsApplicationClock(t *testing.T) {
	store := isolatedPostgres(t)
	for _, file := range []string{"0007_account_deletion_requests.sql", "0014_calendar_coordination.sql"} {
		ddl, err := os.ReadFile(filepath.Join("../../migrations/harness", file))
		if err != nil {
			t.Fatal(err)
		}
		for range 2 {
			if _, err := store.db.Exec(string(ddl)); err != nil {
				t.Fatal(err)
			}
		}
	}
	ctx := t.Context()
	a, b, c := newID("owner_"), newID("owner_"), newID("owner_")
	// The application clock trails the database by a month, so the database
	// alone would read the live request as long expired.
	appNow := time.Now().UTC().Add(-30 * 24 * time.Hour).Truncate(time.Second)
	window := CalendarRange{
		Start: appNow.Add(time.Hour).Format(time.RFC3339), End: appNow.Add(2 * time.Hour).Format(time.RFC3339), Timezone: "UTC",
	}
	live := coordination{ID: newID("calcoord_"), Owners: [2]string{a, b}, Range: window,
		ExpiresAt: appNow.Add(time.Hour), Version: 1}
	if _, err := store.createCoordination(ctx, a, live, appNow); err != nil {
		t.Fatal(err)
	}
	next := coordination{ID: newID("calcoord_"), Owners: [2]string{a, c}, Range: window,
		ExpiresAt: appNow.Add(2 * time.Hour), Version: 1}
	if _, err := store.createCoordination(ctx, a, next, appNow); err != nil {
		t.Fatal(err)
	}
	if _, err := store.readCoordination(ctx, a, live.ID); err != nil {
		t.Fatalf("a live request was cleaned up by the database clock: %v", err)
	}
}

func TestPostgresCalendarCoordinationRLS(t *testing.T) {
	store := isolatedPostgres(t)
	ddl, err := os.ReadFile("../../migrations/harness/0014_calendar_coordination.sql")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := store.db.Exec(string(ddl)); err != nil {
		t.Fatal(err)
	}
	a, b, outsider := newID("owner_"), newID("owner_"), newID("owner_")
	id := newID("calcoord_")
	if _, err := store.db.Exec(`INSERT INTO harness.calendar_coordination
		(id,organizer_id,participant_id,expires_at,payload) VALUES($1,$2,$3,NOW()+interval '1 day','{}')`,
		id, a, b); err != nil {
		t.Fatal(err)
	}
	role := "calendar_coord_rls_" + hashText(id)[:12]
	if _, err := store.db.Exec(`CREATE ROLE ` + role + ` NOLOGIN; GRANT USAGE ON SCHEMA harness TO ` + role +
		`; GRANT SELECT ON harness.calendar_coordination TO ` + role); err != nil {
		t.Fatal(err)
	}
	tx, err := store.db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`SET LOCAL ROLE ` + role); err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct {
		owner string
		count int
	}{{a, 1}, {b, 1}, {outsider, 0}} {
		if _, err := tx.Exec(`SELECT set_config('app.travel_owner',$1,true)`, test.owner); err != nil {
			t.Fatal(err)
		}
		var count int
		if err := tx.QueryRow(`SELECT count(*) FROM harness.calendar_coordination WHERE id=$1`, id).Scan(&count); err != nil || count != test.count {
			t.Fatalf("membership RLS returned %d rows, want %d (%v)", count, test.count, err)
		}
	}
}

func testCoordinationJourney(t *testing.T, store *PostgresStore, scenario string) {
	t.Helper()
	a, b, outsider := newID("owner_"), newID("owner_"), newID("owner_")
	const (
		privateA = "Private-title-sentinel-A"
		privateB = "Private-title-sentinel-B"
		secretID = "private-calendar-identifier"
		base     = "/v1/travel/calendar/coordination"
	)
	owners := map[string]string{"token-a": a, "token-b": b}
	// A competing request runs expiry cleanup against PostgreSQL NOW().
	// Freeze the fixture relative to that clock so the original request survives.
	var now time.Time
	if err := store.db.QueryRowContext(t.Context(), "SELECT NOW()").Scan(&now); err != nil {
		t.Fatal(err)
	}
	zone, err := time.LoadLocation("Asia/Singapore")
	if err != nil {
		t.Fatal(err)
	}
	year, month, day := now.In(zone).Date()
	now = time.Date(year, month, day, 0, 0, 0, 0, zone).UTC()
	start := time.Date(year, month, day+3, 9, 0, 0, 0, zone)
	end := start.Add(2 * time.Hour)
	window := CalendarRange{Start: start.Format(time.RFC3339), End: end.Format(time.RFC3339), Timezone: zone.String()}
	want := BusyWindow{
		Start: start.Add(45 * time.Minute).UTC().Format(time.RFC3339),
		End:   start.Add(75 * time.Minute).UTC().Format(time.RFC3339),
	}
	var mu sync.Mutex
	reads, writes := map[string]int{}, map[string]int{}
	events := map[string]googleEvent{}
	revisions := map[string]string{a: "1", b: "4"}
	var interrupt func()
	var interruptOnce sync.Once
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		owner := owners[strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")]
		if owner == "" {
			t.Error("provider received a credential outside the two verified accounts")
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == "POST" && r.URL.Path == "/freeBusy":
			var req struct {
				Start string              `json:"timeMin"`
				End   string              `json:"timeMax"`
				Zone  string              `json:"timeZone"`
				Items []map[string]string `json:"items"`
			}
			if json.NewDecoder(r.Body).Decode(&req) != nil || req.Zone != window.Timezone || len(req.Items) != 1 || req.Items[0]["id"] != "primary" {
				t.Error("provider query was not scoped to the owner's primary calendar")
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			reads[owner]++
			busy := []map[string]string{}
			if req.Start == start.UTC().Format(time.RFC3339) && req.End == end.UTC().Format(time.RFC3339) {
				if owner == a {
					busy = append(busy, map[string]string{"start": req.Start, "end": want.Start, "summary": privateA})
				} else {
					busy = append(busy, map[string]string{"start": want.End, "end": req.End, "summary": privateB})
				}
			} else if req.Start == want.Start && req.End == want.End {
				if interrupt != nil {
					interruptOnce.Do(interrupt)
				}
				if owner == b && (scenario == "peer_busy_before_first" || scenario == "calendar_changed" && events[a].ID != "") {
					busy = append(busy, map[string]string{"start": req.Start, "end": req.End, "summary": privateB})
				}
			} else {
				t.Errorf("provider read outside pinned time range: %+v", req)
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"timeMin": req.Start, "timeMax": req.End, "calendars": map[string]any{secretID: map[string]any{"busy": busy}},
			})
		case r.Method == "POST" && r.URL.Path == "/calendars/primary/events":
			writes[owner]++
			if scenario == "one_side_failure" && owner == b {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			var event googleEvent
			if json.NewDecoder(r.Body).Decode(&event) != nil || event.Start.DateTime != want.Start || event.End.DateTime != want.End ||
				event.Summary != "Meeting" || len(event.Attendees) != 0 || r.URL.Query().Get("sendUpdates") != "none" {
				t.Error("incorrect write approval target")
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			event.ETag = "fixture-calendar-receipt"
			events[owner] = event
			_ = json.NewEncoder(w).Encode(event)
		case r.Method == "GET" && strings.HasPrefix(r.URL.Path, "/calendars/primary/events/"):
			if fields := r.URL.Query().Get("fields"); fields != "" && fields != "id,status,start,end,extendedProperties(private)" {
				t.Errorf("unexpected peer receipt field mask: %s", fields)
			}
			event, ok := events[owner]
			if !ok || !strings.HasSuffix(r.URL.Path, "/"+event.ID) {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			_ = json.NewEncoder(w).Encode(event)
		default:
			t.Errorf("unexpected provider path: %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer server.Close()

	checkGrant := func(_ context.Context, owner, revision string) error {
		mu.Lock()
		defer mu.Unlock()
		if revision == "" || revisions[owner] != revision {
			return ErrPermissionRequired
		}
		return nil
	}
	writeCredentials := 0
	provider := NewGoogleCalendarProvider(func(_ context.Context, owner string, write bool) (CalendarCredential, error) {
		mu.Lock()
		defer mu.Unlock()
		if scenario == "approval_expires_at_transport" && owner == a && write {
			writeCredentials++
			// Preview and the two preflight checks succeed. The old write
			// approval expires as the final credentials are resolved.
			if writeCredentials == 4 {
				now = now.Add(8 * time.Minute)
			}
		}
		revision := revisions[owner]
		token := "token-b"
		if owner == a {
			token = "token-a"
		}
		if revision == "" {
			return CalendarCredential{}, ErrPermissionRequired
		}
		return CalendarCredential{AccessToken: token, GrantRevision: revision, CheckScope: func(ctx context.Context) error {
			return checkGrant(ctx, owner, revision)
		}}, nil
	}, nil)
	provider.baseURL = server.URL
	provider.client = server.Client()
	newHTTP := func() *HTTP {
		service := NewService(store)
		service.now = func() time.Time { return now }
		service.SetCalendarProvider(provider)
		service.SetCalendarCoordinationGrantCheck(checkGrant)
		return NewHTTP(service, nil)
	}
	handler := newHTTP()
	requestContext := context.Background()
	call := func(owner, method, path string, body any, code int, output any) {
		t.Helper()
		input, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		req := httptest.NewRequestWithContext(requestContext, method, path, strings.NewReader(string(input)))
		rec := httptest.NewRecorder()
		serveOwner(handler, rec, req, owner)
		if rec.Code != code {
			t.Fatalf("%s %s: got %d, want %d, %s", method, path, rec.Code, code, rec.Body.String())
		}
		for _, secret := range []string{privateA, privateB, secretID, "grantRevision", "\"busy\"", "\"owners\""} {
			if strings.Contains(rec.Body.String(), secret) {
				t.Fatalf("coordination exposed %q", secret)
			}
		}
		if projected, ok := output.(*CoordinationStatus); ok {
			*projected = CoordinationStatus{}
		}
		if output != nil && json.Unmarshal(rec.Body.Bytes(), output) != nil {
			t.Fatalf("invalid response: %s", rec.Body)
		}
	}
	var status CoordinationStatus
	draft := CoordinationRequest{PeerAccountID: b, Range: window, IdempotencyKey: "original"}
	call(a, "POST", base, draft, 200, &status)
	path := base + "/" + status.ID
	consent := map[string]bool{"shareBusy": true}
	call(outsider, "GET", path, nil, 404, nil)
	call(outsider, "POST", path+"/share", consent, 404, nil)
	call(b, "POST", path+"/share", map[string]bool{"shareBusy": false}, 400, nil)
	call(a, "POST", path+"/share", consent, 200, &status)
	if status.State != "awaiting_peer" || status.Slot != nil {
		t.Fatalf("slot proposed without both owners: %+v", status)
	}
	mu.Lock()
	readA, readB, writeCount := reads[a], reads[b], len(writes)
	mu.Unlock()
	if readA != 1 || readB != 0 || writeCount != 0 {
		t.Fatalf("wrong owner read or early write: %d %d %d", readA, readB, writeCount)
	}
	// A new service instance has no per-process meeting state.
	handler = newHTTP()
	call(b, "POST", path+"/share", consent, 200, &status)
	if status.State != "slot_found" || status.Slot == nil || *status.Slot != want {
		t.Fatalf("expected unique common half hour: %+v", status)
	}
	var previewA, previewB Proposal
	var operation Operation
	if scenario == "approval_expires_at_transport" {
		now = now.Add(8 * time.Minute)
	}
	call(a, "POST", path+"/preview-booking", struct{}{}, 200, &previewA)
	call(b, "POST", path+"/preview-booking", struct{}{}, 200, &previewB)
	confirmA := ConfirmRequest{ProposalID: previewA.ID, Digest: previewA.Digest, IdempotencyKey: "meeting-a"}
	confirmB := ConfirmRequest{ProposalID: previewB.ID, Digest: previewB.Digest, IdempotencyKey: "meeting-b"}
	if scenario == "approval_expires_at_transport" {
		now = now.Add(8 * time.Minute)
		call(a, "POST", path+"/share", consent, 200, &status)
		call(b, "POST", path+"/share", consent, 200, &status)
		call(a, "POST", path+"/confirm-booking", confirmA, 200, &operation)
		mu.Lock()
		defer mu.Unlock()
		if operation.State != "failed" || now.Before(previewA.ExpiresAt) || writeCredentials != 4 || len(writes) != 0 {
			t.Fatalf("expired approval reached dispatch: state=%s credentials=%d writes=%d", operation.State, writeCredentials, len(writes))
		}
		return
	}
	call(a, "POST", "/v1/travel/calendar/confirm", confirmA, 409, nil)
	call(a, "POST", path+"/confirm-booking", confirmB, 404, nil)
	if scenario == "revoked" {
		call(b, "DELETE", path, nil, 200, nil)
		call(a, "POST", path+"/confirm-booking", confirmA, 409, nil)
		status = CoordinationStatus{}
		call(a, "GET", path, nil, 200, &status)
		if status.State != "revoked" || status.Slot != nil || status.YourBooking != "pending_confirmation" {
			t.Fatalf("revoked evidence remained available: %+v", status)
		}
		return
	}
	if scenario == "revoked_during_validation" {
		mu.Lock()
		interrupt = func() {
			// Projecting a revoked request reads persisted statuses only.
			req := httptest.NewRequest("DELETE", path, nil)
			response := httptest.NewRecorder()
			serveOwner(handler, response, req, b)
			if response.Code != 200 {
				t.Errorf("revoke during first calendar read returned %d", response.Code)
			}
		}
		mu.Unlock()
		call(a, "POST", path+"/confirm-booking", confirmA, 200, &operation)
		mu.Lock()
		defer mu.Unlock()
		if operation.State != "failed" || reads[b] != 1 || len(writes) != 0 {
			t.Fatalf("revocation crossed a protected provider boundary: op=%s reads=%d writes=%d", operation.State, reads[b], len(writes))
		}
		return
	}
	if scenario == "validation_interrupted" || scenario == "pending_grant_changed" {
		var cancel context.CancelFunc
		requestContext, cancel = context.WithCancel(t.Context())
		mu.Lock()
		interrupt = cancel
		mu.Unlock()
		call(a, "POST", path+"/confirm-booking", confirmA, 200, &operation)
		pendingID := operation.ID
		if pendingID == "" || operation.State != "uncertain" || !calendarOperationPending(operation) {
			t.Fatalf("validation interruption must leave a recoverable pending approval: %+v", operation)
		}
		handler = newHTTP()
		requestContext = t.Context()
		if scenario == "pending_grant_changed" {
			mu.Lock()
			revisions[a] = "2"
			mu.Unlock()
			call(a, "POST", path+"/share", consent, 200, &status)
			call(a, "POST", path+"/confirm-booking", confirmA, 403, nil)
			var renewed Proposal
			call(a, "POST", path+"/preview-booking", struct{}{}, 200, &renewed)
			if renewed.ID == previewA.ID {
				t.Fatal("grant change did not replace the old write approval")
			}
			confirmA = ConfirmRequest{ProposalID: renewed.ID, Digest: renewed.Digest, IdempotencyKey: "new-grant-confirm"}
			call(a, "POST", path+"/confirm-booking", confirmA, 200, &operation)
			if operation.ID == pendingID {
				t.Fatal("the old confirmed operation crossed an OAuth grant change")
			}
		} else {
			draft.IdempotencyKey = "competing-request"
			call(a, "POST", base, draft, 200, &status)
			competing := base + "/" + status.ID
			call(a, "POST", competing+"/share", consent, 200, &status)
			call(b, "POST", competing+"/share", consent, 200, &status)
			var competingPreview Proposal
			call(a, "POST", competing+"/preview-booking", struct{}{}, 200, &competingPreview)
			other := ConfirmRequest{ProposalID: competingPreview.ID, Digest: competingPreview.Digest, IdempotencyKey: "competing-confirm"}
			call(a, "POST", competing+"/confirm-booking", other, 409, nil)
			operation = Operation{}
			call(a, "POST", path+"/confirm-booking", confirmA, 200, &operation)
			if operation.ID != pendingID {
				t.Fatal("resume changed the original confirmed operation")
			}
		}
	} else {
		call(a, "POST", path+"/confirm-booking", confirmA, 200, &operation)
	}
	if scenario == "peer_busy_before_first" {
		mu.Lock()
		defer mu.Unlock()
		if operation.State != "failed" || len(writes) != 0 {
			t.Fatalf("peer became busy before the first write: %+v", operation)
		}
		return
	}
	if operation.State != "succeeded" || operation.ReadbackStatus != "verified" {
		t.Fatalf("organizer's own write was not verified: %+v", operation)
	}
	firstOperation := operation.ID
	handler = newHTTP()
	call(a, "POST", path+"/confirm-booking", confirmA, 200, &operation)
	if operation.ID != firstOperation {
		t.Fatal("original confirmation did not replay its receipt")
	}
	call(a, "GET", path, nil, 200, &status)
	if status.YourBooking != "booked" || status.PeerBooking != "pending_confirmation" {
		t.Fatalf("reported the unconfirmed peer as booked: %+v", status)
	}
	if scenario == "authorization_renewed" {
		now = now.Add(16 * time.Minute)
		mu.Lock()
		revisions[b] = "5"
		mu.Unlock()
		call(b, "POST", path+"/confirm-booking", confirmB, 409, nil)
		call(a, "POST", path+"/share", consent, 200, &status)
		if status.YourBooking != "booked" || status.State != "awaiting_peer" || status.Slot != nil {
			t.Fatalf("retained own receipt and waited for peer renewal: %+v", status)
		}
		call(b, "POST", path+"/share", consent, 200, &status)
		if status.Slot == nil || *status.Slot != want {
			t.Fatalf("renewal changed the pinned slot: %+v", status)
		}
		var renewed Proposal
		call(b, "POST", path+"/preview-booking", struct{}{}, 200, &renewed)
		if previewB.ID == renewed.ID {
			t.Fatal("expired participant approval reused")
		}
		call(b, "POST", path+"/confirm-booking", confirmB, 404, nil)
		confirmB = ConfirmRequest{ProposalID: renewed.ID, Digest: renewed.Digest, IdempotencyKey: "renewed-b"}
	}
	if scenario == "peer_event_removed" {
		mu.Lock()
		delete(events, a)
		mu.Unlock()
	}
	call(b, "POST", path+"/confirm-booking", confirmB, 200, &operation)
	call(b, "GET", path, nil, 200, &status)
	mu.Lock()
	defer mu.Unlock()
	if scenario == "peer_event_removed" {
		if status.YourBooking != "failed" || writes[a] != 1 || writes[b] != 0 {
			t.Fatalf("the remaining member wrote after the first event disappeared: %+v", status)
		}
		return
	}
	if status.PeerBooking != "booked" || writes[a] != 1 || events[a].ID == "" {
		t.Fatalf("incorrect organizer receipt or duplicate write: %+v count=%d", status, writes[a])
	}
	switch scenario {
	case "both_booked", "authorization_renewed", "validation_interrupted", "pending_grant_changed":
		if status.YourBooking != "booked" || events[b].ID == "" || events[b].ID == events[a].ID || writes[b] != 1 {
			t.Fatalf("each owner should have one distinct verified event: %+v count=%d", status, writes[b])
		}
	case "one_side_failure":
		if status.YourBooking != "failed" || events[b].ID != "" || writes[b] != 1 {
			t.Fatalf("provider rejection was not surfaced per owner: %+v count=%d", status, writes[b])
		}
	case "calendar_changed":
		if status.YourBooking != "failed" || events[b].ID != "" || writes[b] != 0 {
			t.Fatalf("changed availability did not block the write: %+v count=%d", status, writes[b])
		}
	}
}
