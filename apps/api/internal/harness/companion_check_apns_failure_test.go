package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

// scriptedCheckAPNs gives the check pusher a fake APNs that answers each
// attempt from respond, and counts how often the provider token was dropped.
func scriptedCheckAPNs(t *testing.T, s *Server, respond func(attempt int, w http.ResponseWriter)) (calls, resets *int) {
	t.Helper()
	sent, dropped := 0, 0
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		sent++
		respond(sent, w)
	}))
	t.Cleanup(ts.Close)
	apns := &briefAPNs{
		developmentURL: ts.URL, client: ts.Client(), topic: "com.solocompass.app",
		providerToken: func() (string, error) { return "mock", nil },
		sandboxReset:  func() { dropped++ },
	}
	s.checkPush = apns.sendCheck
	return &sent, &dropped
}

// scriptedActivityAPNs does the same for the island, and records what was
// sent so a test can tell an update from an end.
func scriptedActivityAPNs(t *testing.T, s *Server, respond func(attempt int, w http.ResponseWriter)) (seen *[]activityPush, resets *int) {
	t.Helper()
	var pushes []activityPush
	attempts, dropped := 0, 0
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		attempts++
		raw, _ := io.ReadAll(req.Body)
		var body map[string]any
		_ = json.Unmarshal(raw, &body)
		pushes = append(pushes, activityPush{
			topic: req.Header.Get("apns-topic"), pushType: req.Header.Get("apns-push-type"),
			token: strings.TrimPrefix(req.URL.Path, "/3/device/"), body: body,
		})
		respond(attempts, w)
	}))
	t.Cleanup(ts.Close)
	apns := &briefAPNs{
		developmentURL: ts.URL, client: ts.Client(), topic: "com.solocompass.app",
		providerToken: func() (string, error) { return "mock", nil },
		sandboxReset:  func() { dropped++ },
	}
	s.checkActivityPush = apns.sendActivity
	return &pushes, &dropped
}

// APNs refuses in several different ways and only some of them mean the device
// token is dead. A dead token must be forgotten, a refusal that can pass must
// be retried on the queue's own schedule, and a wrong provider credential must
// not be retried at all.
func TestCheckPushTellsTheWaysAPNsRefusesApart(t *testing.T) {
	for _, scenario := range []struct {
		name       string
		status     int
		reason     string
		wantState  string
		wantReason string
		wantDevice int
		wantResets int
		retries    bool
	}{
		{name: "dead token", status: 400, reason: "BadDeviceToken", wantState: dailybrief.DeliveryFailed, wantReason: checkPushTokenInvalid},
		{name: "token for another topic", status: 400, reason: "DeviceTokenNotForTopic", wantState: dailybrief.DeliveryFailed, wantReason: checkPushTokenInvalid},
		{name: "unregistered token", status: 400, reason: "Unregistered", wantState: dailybrief.DeliveryFailed, wantReason: checkPushTokenInvalid},
		{name: "payload refused", status: 400, reason: "PayloadTooLarge", wantState: dailybrief.DeliveryFailed, wantReason: checkPushRejected, wantDevice: 1},
		{name: "expired provider token", status: 403, reason: "ExpiredProviderToken", wantState: dailybrief.DeliveryPending, wantReason: checkPushQueued, wantDevice: 1, wantResets: 1, retries: true},
		{name: "wrong provider token", status: 403, reason: "InvalidProviderToken", wantState: dailybrief.DeliveryFailed, wantReason: checkPushRejected, wantDevice: 1},
		{name: "provider busy", status: 503, reason: "ServiceUnavailable", wantState: dailybrief.DeliveryPending, wantReason: checkPushQueued, wantDevice: 1, retries: true},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			f, r := newCheckFixture(t)
			s := f.h.srv
			ctx := context.Background()
			calls, resets := scriptedCheckAPNs(t, s, func(attempt int, w http.ResponseWriter) {
				if scenario.retries && attempt > 1 {
					w.WriteHeader(200)
					return
				}
				w.WriteHeader(scenario.status)
				io.WriteString(w, `{"reason":"`+scenario.reason+`"}`)
			})
			f.check("PUT", "/devices/"+r.ID, map[string]any{
				"token": strings.Repeat("a3", 32), "enabled": true, "environment": "development",
			}, 204, nil)
			var v checkState
			f.check("PUT", "", r, 200, &v)
			f.clock = *r.At
			c, err := s.claimCheck(ctx)
			if err != nil {
				t.Fatal(err)
			}
			if err = s.finishCheck(ctx, c, checkDecision{Outcome: "notify", Message: "该出发了"}); err != nil {
				t.Fatal(err)
			}
			if err = s.deliverCheck(ctx); err != nil {
				t.Fatal(err)
			}
			state, reason, status := lastPushAttempt(t, f)
			if state != scenario.wantState || reason != scenario.wantReason || status != scenario.status {
				t.Fatalf("got %q/%q/%d, want %q/%q/%d", state, reason, status, scenario.wantState, scenario.wantReason, scenario.status)
			}
			var devices int
			if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_devices WHERE owner_id=$1`, f.owner).Scan(&devices); err != nil {
				t.Fatal(err)
			}
			if devices != scenario.wantDevice {
				t.Fatalf("%d registrations survived, want %d", devices, scenario.wantDevice)
			}
			if *resets != scenario.wantResets {
				t.Fatalf("the provider token was dropped %d times, want %d", *resets, scenario.wantResets)
			}
			if !scenario.retries {
				if err = s.deliverCheck(ctx); !errors.Is(err, sql.ErrNoRows) {
					t.Fatalf("a refusal that must not be retried was picked up again: %v", err)
				}
				if *calls != 1 {
					t.Fatalf("sent %d times", *calls)
				}
				return
			}
			// The queue paces its own retry: nothing before the minute is up.
			if err = s.deliverCheck(ctx); !errors.Is(err, sql.ErrNoRows) {
				t.Fatalf("a pending alert was retried at once: %v", err)
			}
			f.clock = f.clock.Add(time.Minute + time.Second)
			if err = s.deliverCheck(ctx); err != nil {
				t.Fatal(err)
			}
			state, reason, _ = lastPushAttempt(t, f)
			if state != dailybrief.DeliveryAccepted || reason != checkPushAccepted || *calls != 2 {
				t.Fatalf("the retry did not deliver: %q %q after %d sends", state, reason, *calls)
			}
		})
	}
}

// One unavailable provider must not become a loop of pushes. The activity
// worker claims whatever is free and sleeps only when nothing is, so a push
// that could not be sent has to leave the binding unclaimable for a while —
// and must still be delivered once the provider comes back.
func TestActivityPushBacksOffWhenAPNsIsUnavailable(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	available := false
	seen, _ := scriptedActivityAPNs(t, s, func(_ int, w http.ResponseWriter) {
		if !available {
			w.WriteHeader(503)
			io.WriteString(w, `{"reason":"ServiceUnavailable"}`)
			return
		}
		w.WriteHeader(200)
	})
	var v checkState
	f.check("PUT", "", r, 200, &v)
	f.pinActivity(v.ID, checkActivityTestID, strings.Repeat("a1", 32))
	f.reconcile()
	if len(*seen) != 0 {
		t.Fatalf("unchanged task must not cost a push: %+v", *seen)
	}

	later := v.Next.Add(30 * time.Minute)
	edited := v.checkRule
	edited.At = &later
	f.check("PUT", "", edited, 200, nil)
	f.reconcile()
	if len(*seen) != 1 {
		t.Fatalf("the reschedule cost %d pushes", len(*seen))
	}
	// The provider is still unavailable. The worker must find nothing to do
	// instead of sending the same push again and again.
	for range 5 {
		f.reconcile()
	}
	if len(*seen) != 1 {
		t.Fatalf("an unavailable provider became a loop: %d pushes", len(*seen))
	}

	// A minute later the retry is due, and it still fails.
	f.clock = f.clock.Add(time.Minute + time.Second)
	f.reconcile()
	if len(*seen) != 2 {
		t.Fatalf("the retry did not happen: %d pushes", len(*seen))
	}
	f.reconcile()
	if len(*seen) != 2 {
		t.Fatalf("the retry was not paced: %d pushes", len(*seen))
	}

	// The provider comes back: the same binding is still there, and the island
	// finally moves to the new time.
	available = true
	f.clock = f.clock.Add(time.Minute + time.Second)
	f.reconcile()
	if len(*seen) != 3 {
		t.Fatalf("the island was not updated after the provider came back: %d pushes", len(*seen))
	}
	event, state := activityEvent(t, (*seen)[2])
	if event != "update" {
		t.Fatalf("event = %q", event)
	}
	if got, _ := state["checkDate"].(float64); got != float64(later.UTC().Unix()-appleReferenceEpoch) {
		t.Fatalf("checkDate = %v", got)
	}
	// Converged: nothing changed, so nothing more is sent.
	f.reconcile()
	if len(*seen) != 3 {
		t.Fatalf("a converged island was pushed again: %d pushes", len(*seen))
	}
}

// A token Apple will never accept again must be forgotten at once; a provider
// credential that merely expired must be re-signed and retried, never dropped.
func TestActivityPushForgetsADeadTokenButRetriesAnExpiredProviderToken(t *testing.T) {
	for _, scenario := range []struct {
		name      string
		status    int
		reason    string
		wantRows  int
		wantReset int
	}{
		{name: "dead token", status: 400, reason: "BadDeviceToken", wantRows: 0},
		{name: "expired provider token", status: 403, reason: "ExpiredProviderToken", wantRows: 1, wantReset: 1},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			f, r := newCheckFixture(t)
			s := f.h.srv
			seen, resets := scriptedActivityAPNs(t, s, func(attempt int, w http.ResponseWriter) {
				if attempt > 1 {
					w.WriteHeader(200)
					return
				}
				w.WriteHeader(scenario.status)
				io.WriteString(w, `{"reason":"`+scenario.reason+`"}`)
			})
			var v checkState
			f.check("PUT", "", r, 200, &v)
			f.pinActivity(v.ID, checkActivityTestID, strings.Repeat("b2", 32))
			later := v.Next.Add(30 * time.Minute)
			edited := v.checkRule
			edited.At = &later
			f.check("PUT", "", edited, 200, nil)
			f.reconcile()
			var rows int
			if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_activities WHERE owner_id=$1`, f.owner).Scan(&rows); err != nil {
				t.Fatal(err)
			}
			if rows != scenario.wantRows {
				t.Fatalf("%d bindings survived, want %d", rows, scenario.wantRows)
			}
			if *resets != scenario.wantReset {
				t.Fatalf("the provider token was dropped %d times, want %d", *resets, scenario.wantReset)
			}
			if scenario.wantRows == 0 {
				f.clock = f.clock.Add(time.Minute + time.Second)
				f.reconcile()
				if len(*seen) != 1 {
					t.Fatalf("a dead activity token was tried again: %d pushes", len(*seen))
				}
				return
			}
			// The credential was re-signed, so the binding stays — paced, not looping.
			f.reconcile()
			if len(*seen) != 1 {
				t.Fatalf("an expired credential became a loop: %d pushes", len(*seen))
			}
			f.clock = f.clock.Add(time.Minute + time.Second)
			f.reconcile()
			if len(*seen) != 2 {
				t.Fatalf("the retry did not happen: %d pushes", len(*seen))
			}
			if event, _ := activityEvent(t, (*seen)[1]); event != "update" {
				t.Fatalf("the retry did not update the island: %q", event)
			}
		})
	}
}
