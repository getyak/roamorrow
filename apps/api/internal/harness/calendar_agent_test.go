package harness

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/travel"
	"github.com/getyak/solo-compass/api/migrate"
	"github.com/gin-gonic/gin"
)

type calendarFixtureTransport struct{ base *url.URL }

func (transport calendarFixtureTransport) RoundTrip(input *http.Request) (*http.Response, error) {
	if input.URL.Scheme != "https" || input.URL.Host != "www.googleapis.com" {
		return nil, fmt.Errorf("unexpected calendar fixture destination")
	}
	request := input.Clone(input.Context())
	request.URL.Scheme, request.URL.Host = transport.base.Scheme, transport.base.Host
	return http.DefaultTransport.RoundTrip(request)
}

func TestCalendarAgentSummaryDistinguishesTwoReceipts(t *testing.T) {
	value := travel.CoordinationStatus{State: "slot_found", YourBooking: "booked", PeerBooking: "failed",
		Range: travel.CalendarRange{Timezone: "Asia/Singapore"},
		Slot:  &travel.BusyWindow{Start: "2026-12-07T01:45:00Z", End: "2026-12-07T02:15:00Z"}}
	got := calendarAgentSummary(value, true)
	if !strings.Contains(got, "此连接的日历：已写入并核实") ||
		!strings.Contains(got, "另一方日历：写入失败") ||
		strings.Contains(got, "双方的日历写入均已核实") ||
		!strings.Contains(got, "2026-12-07T09:45:00+08:00") {
		t.Fatal("partial booking was not rendered accurately")
	}
	value.PeerBooking = "booked"
	if !strings.Contains(calendarAgentSummary(value, true), "双方的日历写入均已核实") {
		t.Fatal("the verified second booking was not rendered")
	}
}

func TestPostgresCalendarAgentHandoff(t *testing.T) {
	dsn := os.Getenv("TRAVEL_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("requires dedicated Travel PostgreSQL")
	}
	database, err := url.Parse(dsn)
	if err != nil || database.Hostname() != "127.0.0.1" || !strings.HasPrefix(database.Path, "/travel_eval_") {
		t.Fatal("dedicated loopback travel database required")
	}
	db, err := OpenHarnessDB(dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if err := migrate.Run(db, "../../migrations/harness"); err != nil {
		t.Fatal(err)
	}
	store := NewPostgresStore(db)
	t.Run("both_booked", func(t *testing.T) { verifyCalendarAgentHandoff(t, store, false) })
	t.Run("one_side_failure", func(t *testing.T) { verifyCalendarAgentHandoff(t, store, true) })
}

func verifyCalendarAgentHandoff(t *testing.T, store *PostgresStore, failPeer bool) {
	t.Helper()
	h := newTestHarness(t)
	h.srv.store = store
	h.srv.domainDB = store.db
	for _, fixture := range []struct{ actor, provider string }{{"a", "first-calendar"}, {"b", "second-calendar"}, {"c", "outsider"}} {
		id, err := randomToken(16)
		if err != nil {
			t.Fatal(err)
		}
		h.auth(fixture.actor, id, fixture.actor+"@example.test")
		if err := store.SaveProfile(t.Context(), Profile{UserID: id, AIContextConsent: true}); err != nil {
			t.Fatal(err)
		}
		encrypted, err := h.srv.crypto.SealToken(id, purposeAccess, []byte(fixture.provider))
		if err != nil {
			t.Fatal(err)
		}
		if err := store.ReplaceConnection(t.Context(), id, 0, StoredTokens{
			AccessEnc: encrypted, RefreshEnc: []byte{}, TokenType: "Bearer", GoogleSubject: fixture.provider,
			ExpiresAt: time.Now().Add(time.Hour), Scopes: []string{ScopeCalendarReadonly, ScopeCalendarEventsOwned},
		}); err != nil {
			t.Fatal(err)
		}
	}
	zone, err := time.LoadLocation("Asia/Singapore")
	if err != nil {
		t.Fatal(err)
	}
	local := time.Now().In(zone)
	untilNextMonday := (int(time.Monday)-int(local.Weekday())+6)%7 + 1
	start := time.Date(local.Year(), local.Month(), local.Day()+untilNextMonday, 9, 0, 0, 0, zone).UTC()
	window := travel.CalendarRange{Start: start.Format(time.RFC3339), End: start.Add(2 * time.Hour).Format(time.RFC3339), Timezone: zone.String()}
	slot := travel.BusyWindow{Start: start.Add(45 * time.Minute).Format(time.RFC3339), End: start.Add(75 * time.Minute).Format(time.RFC3339)}
	const private = "PRIVATE APPOINTMENT TITLE sentinel"
	type event struct {
		ID    string `json:"id"`
		Start struct {
			Instant string `json:"dateTime"`
		} `json:"start"`
		End struct {
			Instant string `json:"dateTime"`
		} `json:"end"`
	}
	var mu sync.Mutex
	reads, writes := 0, 0
	events := map[string]map[string]any{}
	provider := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		actor := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		if actor != "first-calendar" && actor != "second-calendar" {
			t.Error("no calendar traffic is allowed for the outsider")
			w.WriteHeader(http.StatusForbidden)
			return
		}
		switch {
		case r.Method == "POST" && r.URL.Path == "/calendar/v3/freeBusy":
			reads++
			var request struct {
				Start string `json:"timeMin"`
				End   string `json:"timeMax"`
			}
			if json.NewDecoder(r.Body).Decode(&request) != nil {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			busy := []map[string]string{}
			if request.Start == window.Start && request.End == window.End {
				interval := travel.BusyWindow{Start: window.Start, End: slot.Start}
				if actor == "second-calendar" {
					interval = travel.BusyWindow{Start: slot.End, End: window.End}
				}
				busy = append(busy, map[string]string{"start": interval.Start, "end": interval.End, "summary": private})
			} else if request.Start != slot.Start || request.End != slot.End {
				t.Error("provider received a range outside the authorized request")
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"timeMin": request.Start, "timeMax": request.End,
				"calendars": map[string]any{"private-calendar-id": map[string]any{"busy": busy}}})
		case r.Method == "POST" && r.URL.Path == "/calendar/v3/calendars/primary/events":
			writes++
			if failPeer && actor == "second-calendar" {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			raw, err := io.ReadAll(r.Body)
			var written event
			var document map[string]any
			if err != nil || json.Unmarshal(raw, &written) != nil || json.Unmarshal(raw, &document) != nil ||
				written.ID == "" || written.Start.Instant != slot.Start || written.End.Instant != slot.End {
				t.Error("provider received a write outside the approved half hour")
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			document["etag"] = "fixture-v1"
			events[actor] = document
			_ = json.NewEncoder(w).Encode(document)
		case r.Method == "GET" && strings.HasPrefix(r.URL.Path, "/calendar/v3/calendars/primary/events/"):
			document := events[actor]
			if document == nil || document["id"] != strings.TrimPrefix(r.URL.Path, "/calendar/v3/calendars/primary/events/") {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			_ = json.NewEncoder(w).Encode(document)
		default:
			t.Error("unexpected calendar request")
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer provider.Close()
	providerURL, _ := url.Parse(provider.URL)
	backend := httptest.NewUnstartedServer(nil)
	h.srv.cfg.CalendarAgentOrigin = "http://" + backend.Listener.Addr().String()
	h.engine = gin.New()
	h.srv.registerTravel(h.engine, calendarFixtureTransport{base: providerURL})
	var agentMessages []string
	backend.Config.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == calendarAgentPath+"/message:send" {
			raw, err := io.ReadAll(io.LimitReader(r.Body, maxBodyJSON+1))
			if err != nil {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			mu.Lock()
			agentMessages = append(agentMessages, string(raw))
			mu.Unlock()
			r.Body = io.NopCloser(bytes.NewReader(raw))
		}
		h.engine.ServeHTTP(w, r)
	})
	backend.Start()
	defer backend.Close()

	const base = "/v1/travel/calendar/coordination"
	participant, _ := h.verify.Verify(t.Context(), "b")
	w := doJSON(t, h, "POST", base, "a", travel.CoordinationRequest{PeerAccountID: participant.ID, Range: window, IdempotencyKey: "calendar-agent"})
	if w.Code != 200 {
		t.Fatal("could not create a paired coordination")
	}
	id := decodeBody(t, w)["id"].(string)
	requestPath := base + "/" + id
	grantPath := requestPath + "/agent-connection"
	if denied := doJSON(t, h, "POST", grantPath, "c", map[string]bool{"allowStatus": true}); denied.Code != 404 {
		t.Fatal("outsider could issue an Agent grant")
	}
	issue := func(actor string) map[string]any {
		response := doJSON(t, h, "POST", grantPath, actor, map[string]bool{"allowStatus": true})
		if response.Code != 201 || response.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("could not issue account-bound Agent grant: %d", response.Code)
		}
		return decodeBody(t, response)
	}
	old := issue("a")
	a, b := issue("a"), issue("b")
	if denied := doJSON(t, h, "POST", requestPath+"/confirm-booking", a["token"].(string), struct{}{}); denied.Code != 401 {
		t.Fatal("scoped Agent credential reached the owner calendar write route")
	}

	// A fresh server uses the same database and encryption key. Its grants
	// must survive without any per-process request registry.
	h.srv = NewServer(h.srv.cfg, store, store.db)
	h.srv.verifier = h.verify
	h.srv.google = h.google
	h.engine = gin.New()
	h.srv.registerTravel(h.engine, calendarFixtureTransport{base: providerURL})
	send := func(grant map[string]any, text string, want int) string {
		raw, _ := json.Marshal(map[string]any{"message": map[string]any{
			"role": "ROLE_USER", "messageId": "fixture-message", "parts": []map[string]string{{"text": text}},
		}})
		request := httptest.NewRequest("POST", calendarAgentPath+"/message:send", bytes.NewReader(raw))
		request.Header.Set("A2A-Version", "1.0")
		request.Header.Set("Authorization", "Bearer "+grant["token"].(string))
		response := httptest.NewRecorder()
		h.engine.ServeHTTP(response, request)
		if response.Code != want {
			t.Fatalf("Agent request returned %d, wanted %d", response.Code, want)
		}
		payload := response.Body.String()
		for _, rejected := range []string{private, "private-calendar-id", "busy\"", "operationId", "grantRevision", id,
			a["token"].(string), b["token"].(string), "first-calendar", "second-calendar"} {
			if strings.Contains(payload, rejected) {
				t.Fatal("Agent response exposed private or internal material")
			}
		}
		return payload
	}
	// A retained, rotated bearer cannot exhaust the active owner's status
	// budget or the native coordination's separate account limits.
	for range 30 {
		send(old, "Get status", 401)
	}
	if got := send(a, "共享忙闲并写入两边", 200); !strings.Contains(got, "等待此连接的账号共享忙闲") {
		t.Fatal("an Agent message implicitly authorized calendar access")
	}
	for _, member := range []string{"a", "b"} {
		share := doJSON(t, h, "POST", requestPath+"/share", member, map[string]bool{"shareBusy": true})
		if share.Code != 200 {
			t.Fatalf("member could not share independently: %d", share.Code)
		}
	}
	if result := send(a, "查询共同空闲", 200); !strings.Contains(result, "共同空闲的 30 分钟") {
		t.Fatal("Agent could not read the authorized common slot")
	}
	mu.Lock()
	readsBeforeHandoff := reads
	mu.Unlock()
	verifyAgentRoomClient(t, a, b, failPeer, "availability")
	mu.Lock()
	beforeBookingUnaffected := writes == 0 && reads == readsBeforeHandoff
	mu.Unlock()
	if !beforeBookingUnaffected {
		t.Fatal("the availability handoff accessed the provider or wrote a calendar")
	}
	for _, member := range []string{"a", "b"} {
		preview := doJSON(t, h, "POST", requestPath+"/preview-booking", member, struct{}{})
		if preview.Code != 200 {
			t.Fatalf("owned calendar preview failed: %d", preview.Code)
		}
		intent := decodeBody(t, preview)
		operation := doJSON(t, h, "POST", requestPath+"/confirm-booking", member, travel.ConfirmRequest{
			ProposalID: intent["id"].(string), Digest: intent["digest"].(string), IdempotencyKey: "calendar-owner-" + member,
		})
		if operation.Code != 200 {
			t.Fatalf("owned calendar confirmation failed: %d", operation.Code)
		}
	}
	mu.Lock()
	oldReads, oldWrites := reads, writes
	count := len(events)
	mu.Unlock()
	if oldWrites != 2 || count != map[bool]int{true: 1, false: 2}[failPeer] {
		t.Fatal("calendar fixture did not produce the expected independent writes")
	}
	aText := send(a, "两个日历都安排好了吗", 200)
	bText := send(b, "两个日历都安排好了吗", 200)
	t.Logf("independent provider readback: verified events=%d, create requests=%d", count, oldWrites)
	if failPeer {
		t.Log("partial owner reply:", aText)
		t.Log("partial peer reply:", bText)
	}
	if failPeer {
		if strings.Contains(aText+bText, "双方的日历写入均已核实") || !strings.Contains(aText, "另一方日历：写入失败") ||
			!strings.Contains(bText, "此连接的日历：写入失败") {
			t.Fatal("Agent reply did not distinguish the partially successful booking")
		}
	} else if !strings.Contains(aText, "双方的日历写入均已核实") || !strings.Contains(bText, "双方的日历写入均已核实") {
		t.Fatal("two provider receipts did not produce the verified completion result")
	}
	verifyAgentRoomClient(t, a, b, failPeer, "bookings")
	if os.Getenv("AGENTROOM_A2A_TEST_ENTRY") != "" {
		mu.Lock()
		messages := append([]string(nil), agentMessages...)
		mu.Unlock()
		var availabilityHandoff, bookingHandoff bool
		for _, message := range messages {
			if strings.Contains(message, private) || strings.Contains(message, "private-calendar-id") ||
				strings.Contains(message, a["token"].(string)) || strings.Contains(message, b["token"].(string)) {
				t.Fatal("Agent handoff wire included private calendar or credential data")
			}
			if strings.Contains(message, "根据前序结果核对双方安排") && strings.Contains(message, "previousResults") {
				availabilityHandoff = availabilityHandoff || strings.Contains(message, "此连接的日历：待本人确认")
				bookingHandoff = bookingHandoff || strings.Contains(message, "此连接的日历：已写入并核实")
			}
		}
		if !availabilityHandoff || !bookingHandoff {
			t.Fatal("the second Agent did not receive the authorized first result at both phases")
		}
	}
	mu.Lock()
	if reads != oldReads || writes != oldWrites {
		mu.Unlock()
		t.Fatal("an Agent status call dispatched a calendar provider request")
	}
	mu.Unlock()
	if revoked := doJSON(t, h, "DELETE", grantPath, "b", nil); revoked.Code != 200 {
		t.Fatal("could not revoke the peer's own Agent grant")
	}
	send(b, "Get status", 401)
	send(a, "Get status", 200)
	if revoked := doJSON(t, h, "DELETE", requestPath, "a", nil); revoked.Code != 200 {
		t.Fatal("could not withdraw the coordination")
	}
	send(a, "Get status", 401)
}

func verifyAgentRoomClient(t *testing.T, a, b map[string]any, partial bool, stage string) {
	t.Helper()
	entry := os.Getenv("AGENTROOM_A2A_TEST_ENTRY")
	if entry == "" {
		return
	}
	payload, err := json.Marshal(map[string]any{"entry": entry, "a": a, "b": b, "partial": partial, "stage": stage})
	if err != nil {
		t.Fatal(err)
	}
	command := exec.CommandContext(t.Context(), "node", "testdata/calendar_agentroom.mjs")
	command.Stdin = bytes.NewReader(payload)
	output, err := command.CombinedOutput()
	if err != nil {
		t.Fatalf("AgentRoom messenger fixture failed: %v (%s)", err, sanitizeCalendarClientOutput(string(output), a, b))
	}
	t.Log(sanitizeCalendarClientOutput(string(output), a, b))
}

func sanitizeCalendarClientOutput(output string, grants ...map[string]any) string {
	for _, grant := range grants {
		output = strings.ReplaceAll(output, grant["token"].(string), "[REDACTED]")
	}
	return strings.TrimSpace(output)
}
