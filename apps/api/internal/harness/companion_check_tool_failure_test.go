package harness

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// receiptCapturingCheckWorker replays one wake-up and keeps what the host
// handed back to the model after each tool call, so a test can see the very
// words the model was given.
type receiptCapturingCheckWorker struct {
	events   []string
	runBody  chan string
	receipts chan string
}

func newReceiptCapturingCheckWorker(t *testing.T, events ...string) (*httptest.Server, *receiptCapturingCheckWorker) {
	t.Helper()
	w := &receiptCapturingCheckWorker{events: events, runBody: make(chan string, 4), receipts: make(chan string, 4)}
	ts := httptest.NewServer(http.HandlerFunc(func(res http.ResponseWriter, req *http.Request) {
		switch req.URL.Path {
		case "/v1/companion/run":
			body, _ := io.ReadAll(req.Body)
			select {
			case w.runBody <- string(body):
			default:
			}
			flusher, _ := res.(http.Flusher)
			for _, event := range w.events {
				io.WriteString(res, event+"\n")
				if flusher != nil {
					flusher.Flush()
				}
			}
		case "/v1/companion/receipt":
			body, _ := io.ReadAll(req.Body)
			select {
			case w.receipts <- string(body):
			default:
			}
			res.WriteHeader(http.StatusOK)
		default:
			res.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(ts.Close)
	return ts, w
}

// A provider that cannot answer must never turn into a number. Every way the
// route provider can fail ends in the same honest answer, with no duration, no
// distance and no link for the model to quote.
func TestTravelTimeToolNeverInventsADurationWhenTheProviderFails(t *testing.T) {
	s := NewServer(Config{GoogleRoutesAPIKey: "fixture", GoogleRoutesAccount: "traveler"}, nil, nil)
	at := time.Date(2026, 12, 21, 7, 0, 0, 0, time.UTC)
	const args = `{"city":"Kyoto","country":"JP","stops":["Hotel","Pier"],"mode":"drive"}`
	for _, scenario := range []struct {
		name    string
		status  int
		payload string
		fail    bool
	}{
		{name: "provider error", status: 500, payload: `{"error":{"code":500}}`},
		{name: "unreadable answer", status: 200, payload: `not json at all`},
		{name: "no route", status: 200, payload: `{"routes":[]}`},
		{name: "wrong number of legs", status: 200, payload: `{"routes":[{"legs":[{"distanceMeters":2400,"duration":"1800s"},{"distanceMeters":100,"duration":"60s"}]}]}`},
		{name: "zero duration", status: 200, payload: `{"routes":[{"legs":[{"distanceMeters":2400,"duration":"0s"}]}]}`},
		{name: "missing distance", status: 200, payload: `{"routes":[{"legs":[{"duration":"1800s"}]}]}`},
		{name: "unreachable provider", fail: true},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			s.socialClient.Transport = travelRoundTrip(func(*http.Request) (*http.Response, error) {
				if scenario.fail {
					return nil, errors.New("dial tcp: connection refused")
				}
				return &http.Response{StatusCode: scenario.status, Body: io.NopCloser(strings.NewReader(scenario.payload))}, nil
			})
			e := &toolEnv{s: s, ident: Identity{ID: "traveler"}, referenceAt: at, check: &checkRunContext{},
				checkLabels: "在 Kyoto 赶船：从 Hotel 到 Pier 之前提醒我动身"}
			result, err := checkTravelTimeTool.run(context.Background(), e, json.RawMessage(args))
			if err != nil {
				t.Fatal(err)
			}
			if result.Status != "error" || result.Error != "route_unavailable" {
				t.Fatalf("a failed provider became %+v", result)
			}
			if result.Data != nil || len(result.Provenance) != 0 {
				t.Fatalf("a failed provider still produced evidence: %+v", result)
			}
		})
	}
}

// The same for the public web: a lookup that could not be made says so, and
// carries no page the model could quote as if it had read one.
func TestPlaceStatusToolSaysSoWhenTheProviderFails(t *testing.T) {
	f, _ := newCheckFixture(t)
	s := f.h.srv
	// Research is metered per account, so the lookup needs a real account row.
	const account = "cc330000-0000-4000-8000-0000000000f1"
	if _, err := f.db.Exec(`INSERT INTO harness.accounts(id,email,email_verified_at,password_hash)
 VALUES ($1,'place-status-failure@example.invalid',now(),'test-only')`, account); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _, _ = f.db.Exec("DELETE FROM harness.accounts WHERE id=$1", account) })
	s.cfg.TavilyAPIKey = "fixture"
	s.accountAuth = &firstPartyAuth{db: f.db}
	at := time.Date(2026, 12, 21, 7, 0, 0, 0, time.UTC)
	const args = `{"city":"Kyoto","place":"Pier","topic":"opening_hours"}`
	for _, scenario := range []struct {
		name    string
		status  int
		payload string
		fail    bool
	}{
		{name: "provider error", status: 500, payload: `{"error":"upstream"}`},
		{name: "unreadable answer", status: 200, payload: `not json at all`},
		{name: "no results field", status: 200, payload: `{"answer":"nothing"}`},
		{name: "unreachable provider", fail: true},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			s.webSearchClient.Transport = travelRoundTrip(func(*http.Request) (*http.Response, error) {
				if scenario.fail {
					return nil, errors.New("dial tcp: connection refused")
				}
				return &http.Response{StatusCode: scenario.status, Body: io.NopCloser(strings.NewReader(scenario.payload))}, nil
			})
			e := &toolEnv{s: s, ident: Identity{ID: account}, referenceAt: at, check: &checkRunContext{},
				checkLabels: "在 Kyoto 赶船：去 Pier 之前提醒我动身"}
			result, err := checkPlaceStatusTool.run(context.Background(), e, json.RawMessage(args))
			if err != nil {
				t.Fatal(err)
			}
			if result.Status != "error" || result.Error != "provider_unavailable" {
				t.Fatalf("a failed lookup became %+v", result)
			}
			if result.Data != nil || len(result.Provenance) != 0 {
				t.Fatalf("a failed lookup still produced evidence: %+v", result)
			}
		})
	}
}

// When a tool could not verify anything, the model is told so and is handed no
// number to repeat. The wake-up still finishes, and the trace keeps the
// failure next to the decision it led to.
func TestWakeUpIsToldWhenAToolCouldNotVerify(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	s.cfg.GoogleRoutesAPIKey = "fixture"
	s.cfg.GoogleRoutesAccount = f.owner
	s.socialClient.Transport = travelRoundTrip(func(*http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: 500, Body: io.NopCloser(strings.NewReader(`{"error":{"code":500}}`))}, nil
	})
	r.Goal = "在 Kyoto 赶船：从 Hotel 到 Pier 之前提醒我动身"
	r.Routes = true
	r.TravelTime = true
	var v checkState
	f.check("PUT", "", r, 200, &v)
	ts, worker := newReceiptCapturingCheckWorker(t,
		toolEvent("call-1", "check_travel_time", `{"city":"Kyoto","country":"JP","stops":["Hotel","Pier"],"mode":"drive"}`),
		completeEvent(`{"outcome":"quiet","reason":"the route could not be verified"}`),
	)
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatalf("a failed tool call must not cost the whole wake-up: %v", err)
	}
	<-worker.runBody
	var receipt struct{ ID, Content string }
	if err = json.Unmarshal([]byte(<-worker.receipts), &receipt); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(receipt.Content, `"status":"error"`) || !strings.Contains(receipt.Content, "route_unavailable") {
		t.Fatalf("the model was not told the tool failed: %s", receipt.Content)
	}
	for _, forbidden := range []string{"duration_s", "distance_m", "retrievedAt", "google.com/maps"} {
		if strings.Contains(receipt.Content, forbidden) {
			t.Fatalf("a failed tool still handed the model %q: %s", forbidden, receipt.Content)
		}
	}
	if !hasCheckTrace(checkTraceEntries(t, f, c.Lease), "check_travel_time", "error", "route_unavailable") {
		t.Fatalf("the trace does not record the failed tool call: %+v", checkTraceEntries(t, f, c.Lease))
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 0 {
		t.Fatalf("a wake-up that verified nothing still spoke: %+v", feed.Messages)
	}
}
