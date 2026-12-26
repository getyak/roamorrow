package harness

import (
	"context"
	"database/sql"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

// An alert that never arrived must say why. "Skipped" told the traveler
// nothing, so every way of not delivering now keeps its own reason.
func TestCompanionCheckAlertReasons(t *testing.T) {
	want := map[string]string{
		"accepted":      checkPushAccepted,
		"revoked":       checkPushRevoked,
		"rotated":       checkPushRevoked,
		"read":          checkPushAlreadySeen,
		"edited":        checkPushSuperseded,
		"muted":         checkPushMutedToday,
		"stale":         checkPushStale,
		"token_invalid": checkPushTokenInvalid,
		"rejected":      checkPushRejected,
		"unknown":       checkPushUnknown,
	}
	for _, scenario := range []string{"accepted", "revoked", "rotated", "read", "edited", "muted", "stale", "token_invalid", "rejected", "unknown"} {
		t.Run(scenario, func(t *testing.T) {
			f, r := newCheckFixture(t)
			s := f.h.srv
			ctx := context.Background()
			token := strings.Repeat("a3", 32)
			url := "/devices/" + r.ID
			device := map[string]any{"token": token, "enabled": true, "environment": "development"}
			calls := 0
			ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
				calls++
				switch scenario {
				case "token_invalid":
					w.WriteHeader(410)
				case "rejected":
					w.WriteHeader(400)
					io.WriteString(w, `{"reason":"PayloadTooLarge"}`)
				default:
					w.WriteHeader(200)
				}
			}))
			defer ts.Close()
			apns := &briefAPNs{developmentURL: ts.URL, client: ts.Client(), topic: "com.solocompass.app", providerToken: func() (string, error) { return "mock", nil }}
			s.checkPush = apns.sendCheck
			f.check("PUT", url, device, 204, nil)
			var v checkState
			f.check("PUT", "", r, 200, &v)
			f.clock = *r.At
			c, e := s.claimCheck(ctx)
			if e != nil {
				t.Fatal(e)
			}
			if e = s.finishCheck(ctx, c, checkDecision{Outcome: "notify", Message: "该出发了"}); e != nil {
				t.Fatal(e)
			}
			switch scenario {
			case "revoked":
				f.check("PUT", url, map[string]bool{"enabled": false}, 204, nil)
			case "rotated":
				device["token"] = strings.Repeat("b4", 32)
				f.check("PUT", url, device, 204, nil)
			case "read":
				f.check("POST", "/seen/"+c.Lease, nil, 204, nil)
			case "edited":
				r.Revision = 2
				r.Enabled = false
				f.check("PUT", "", r, 200, nil)
			case "muted":
				// The traveler answers the very message this alert was queued
				// for with "not today". The alert must not go out, and the
				// reason must say whose decision that was.
				f.check("PUT", "/feedback/"+c.Lease, map[string]string{"choice": "mute_today"}, 204, nil)
			case "stale":
				f.clock = f.clock.Add(6 * time.Minute)
			case "unknown":
				s.checkPush = func(context.Context, dailybrief.Delivery) briefPushOutcome {
					calls++
					return briefPushOutcome{state: dailybrief.DeliveryUnknown}
				}
			}
			if e = s.deliverCheck(ctx); e != nil {
				t.Fatal(e)
			}
			state, reason, status := lastPushAttempt(t, f)
			if reason != want[scenario] {
				t.Fatalf("reason %q, want %q (state %q)", reason, want[scenario], state)
			}
			var devices int
			if e = f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_devices WHERE owner_id=$1`, f.owner).Scan(&devices); e != nil {
				t.Fatal(e)
			}
			switch scenario {
			case "token_invalid":
				if devices != 0 {
					t.Fatal("a dead token stayed registered")
				}
			case "rejected":
				if devices != 1 {
					t.Fatal("a retryable rejection must not revoke the device")
				}
				if status != 400 {
					t.Fatalf("status %d", status)
				}
			}
			// The app must be able to explain the same thing to the traveler.
			// A message the traveler already read is no longer in the feed.
			if scenario == "read" {
				return
			}
			var feed checkFeed
			f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
			if len(feed.Messages) != 1 || feed.Messages[0].Delivery != want[scenario] {
				t.Fatalf("feed hides the reason: %+v", feed.Messages)
			}
		})
	}
}

func lastPushAttempt(t *testing.T, f *dailyBriefPostgresFixture) (state, reason string, status int) {
	t.Helper()
	var code sql.NullInt64
	if err := f.db.QueryRow(`SELECT push_state,push_reason,push_status FROM harness.companion_check_results
 WHERE owner_id=$1 ORDER BY occurred_at DESC LIMIT 1`, f.owner).Scan(&state, &reason, &code); err != nil {
		t.Fatal(err)
	}
	return state, reason, int(code.Int64)
}

// The 48 hour lease is a real limit. Crossing it must not silently extend
// itself, and it must be recoverable by simply opening the app again.
func TestCompanionCheckLeaseLapsesAndRecovers(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	url := "/devices/" + r.ID
	device := map[string]any{"token": strings.Repeat("c5", 32), "enabled": true, "environment": "development"}
	calls := 0
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		calls++
		w.WriteHeader(200)
	}))
	defer ts.Close()
	apns := &briefAPNs{developmentURL: ts.URL, client: ts.Client(), topic: "com.solocompass.app", providerToken: func() (string, error) { return "mock", nil }}
	s.checkPush = apns.sendCheck
	f.check("PUT", url, device, 204, nil)

	var before checkDeliveryState
	f.check("GET", "/delivery", nil, 200, &before)
	if before.State != checkDeliveryReady || before.LeaseHours != 48 || before.DeviceID != r.ID {
		t.Fatalf("fresh registration: %+v", before)
	}

	// Two days without opening the app.
	f.clock = f.clock.Add(49 * time.Hour)
	var lapsed checkDeliveryState
	f.check("GET", "/delivery", nil, 200, &lapsed)
	if lapsed.State != checkPushLeaseExpired || lapsed.ExpiresAt == nil {
		t.Fatalf("lapsed lease is not reported: %+v", lapsed)
	}

	at := f.clock.Add(time.Minute)
	r.At = &at
	var v checkState
	f.check("PUT", "", r, 200, &v)
	f.clock = at
	c, e := s.claimCheck(ctx)
	if e != nil {
		t.Fatal(e)
	}
	if e = s.finishCheck(ctx, c, checkDecision{Outcome: "notify", Message: "该出发了"}); e != nil {
		t.Fatal(e)
	}
	state, reason, _ := lastPushAttempt(t, f)
	if state != "" || reason != checkPushLeaseExpired {
		t.Fatalf("expired lease was not explained: %q %q", state, reason)
	}
	if e = s.deliverCheck(ctx); !errors.Is(e, sql.ErrNoRows) {
		t.Fatal("an alert was queued for a lapsed lease")
	}
	if calls != 0 {
		t.Fatalf("sent %d alerts to a lapsed lease", calls)
	}

	// Opening the app renews the lease under a new delivery identity, so an
	// alert queued for the old binding can never be replayed into it.
	f.check("PUT", url, device, 204, nil)
	var renewed checkDeliveryState
	f.check("GET", "/delivery", nil, 200, &renewed)
	if renewed.State != checkDeliveryReady {
		t.Fatalf("renewal did not restore delivery: %+v", renewed)
	}
	if renewed.LastAlert == nil || renewed.LastAlert.Reason != checkPushLeaseExpired {
		t.Fatalf("the last attempt is not auditable: %+v", renewed.LastAlert)
	}
}

// "No alert" has several honest causes, and none of them is the companion
// staying quiet.
func TestCompanionCheckExplainsAMissingAlert(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) { w.WriteHeader(200) }))
	defer ts.Close()
	apns := &briefAPNs{developmentURL: ts.URL, client: ts.Client(), topic: "com.solocompass.app", providerToken: func() (string, error) { return "mock", nil }}
	s.checkPush = apns.sendCheck

	// Alerts switched off on this task: the note stays, the alert does not.
	r.Notify = false
	var v checkState
	f.check("PUT", "", r, 200, &v)
	f.clock = *r.At
	c, e := s.claimCheck(ctx)
	if e != nil {
		t.Fatal(e)
	}
	if e = s.finishCheck(ctx, c, checkDecision{Outcome: "notify", Message: "该出发了"}); e != nil {
		t.Fatal(e)
	}
	if _, reason, _ := lastPushAttempt(t, f); reason != checkPushNotAuthorized {
		t.Fatalf("reason %q", reason)
	}
	var delivery checkDeliveryState
	f.check("GET", "/delivery", nil, 200, &delivery)
	if delivery.State != checkPushNoDevice || delivery.LastAlert == nil || delivery.LastAlert.Reason != checkPushNotAuthorized {
		t.Fatalf("delivery state: %+v", delivery)
	}

	// Alerts allowed again, but this account never registered a device.
	var current checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &current)
	r.Notify = true
	r.Revision = current.Items[0].Revision
	at := f.clock.Add(time.Minute)
	r.At = &at
	f.check("PUT", "", r, 200, &v)
	f.clock = at
	c, e = s.claimCheck(ctx)
	if e != nil {
		t.Fatal(e)
	}
	if e = s.finishCheck(ctx, c, checkDecision{Outcome: "notify", Message: "现在该出发了"}); e != nil {
		t.Fatal(e)
	}
	if _, reason, _ := lastPushAttempt(t, f); reason != checkPushNoDevice {
		t.Fatalf("reason %q", reason)
	}

	// A server without push credentials says so instead of pretending.
	s.checkPush = nil
	f.check("GET", "/delivery", nil, 200, &delivery)
	if delivery.State != checkPushSenderDisabled {
		t.Fatalf("delivery state: %+v", delivery)
	}
}
