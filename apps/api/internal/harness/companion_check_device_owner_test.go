package harness

import (
	"context"
	"database/sql"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// cleanOtherOwner removes what the second account created, so one test never
// leaves a device or an activity behind for the next one.
func cleanOtherOwner(t *testing.T, f *dailyBriefPostgresFixture) {
	t.Helper()
	t.Cleanup(func() {
		for _, table := range []string{"companion_check_activities", "companion_check_devices", "companion_check_results", "companion_checks", "companion_messages", "companion_conversations"} {
			if _, e := f.db.Exec("DELETE FROM harness."+table+" WHERE owner_id=$1", f.other); e != nil {
				t.Error(e)
			}
		}
	})
}

// attachCheckAPNs gives the server a sender, which a device registration
// needs, and counts what it was asked to send.
func attachCheckAPNs(t *testing.T, s *Server) *int {
	t.Helper()
	calls := 0
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		calls++
		w.WriteHeader(200)
	}))
	t.Cleanup(ts.Close)
	apns := &briefAPNs{developmentURL: ts.URL, client: ts.Client(), topic: "com.solocompass.app", providerToken: func() (string, error) { return "mock", nil }}
	s.checkPush = apns.sendCheck
	return &calls
}

// A device belongs to one account at a time. Signing out tries to revoke the
// previous account's registration and that request can fail, so the server
// must not keep delivering the previous account's alerts to a device that
// now belongs to someone else — even when the APNs token changed in between.
func TestDeviceBelongsToOneAccountAtATime(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	cleanOtherOwner(t, f)
	calls := attachCheckAPNs(t, s)
	url := "/devices/" + r.ID
	f.check("PUT", url, map[string]any{"token": strings.Repeat("a3", 32), "enabled": true, "environment": "development"}, 204, nil)

	// The same device signs in as another account, with a rotated token.
	if res := doJSON(t, f.h, "PUT", checkPath+url, dailyBriefOtherToken, map[string]any{"token": strings.Repeat("b4", 32), "enabled": true, "environment": "development"}); res.Code != 204 {
		t.Fatalf("the second account could not register the device: %d %s", res.Code, res.Body)
	}
	devices := func(owner string) int {
		t.Helper()
		var n int
		if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_devices WHERE owner_id=$1`, owner).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	if mine, theirs := devices(f.owner), devices(f.other); mine != 0 || theirs != 1 {
		t.Fatalf("the device is still registered to the previous account: mine=%d theirs=%d", mine, theirs)
	}

	// The previous account's alert must not be queued for that device.
	var v checkState
	f.check("PUT", "", r, 200, &v)
	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.finishCheck(ctx, c, checkDecision{Outcome: "notify", Message: "该出发了"}); err != nil {
		t.Fatal(err)
	}
	state, reason, _ := lastPushAttempt(t, f)
	if state != "" || reason != checkPushNoDevice {
		t.Fatalf("an alert was queued for a device that now belongs to another account: %q %q", state, reason)
	}
	if err = s.deliverCheck(ctx); !errors.Is(err, sql.ErrNoRows) {
		t.Fatalf("an alert was delivered for that device: %v", err)
	}
	if *calls != 0 {
		t.Fatalf("%d alerts were sent to the other account's device", *calls)
	}
}

// Turning alerts off is a statement about the device, not about one account:
// the account that was signed in before must lose it too.
func TestDisablingTheDeviceDropsEveryAccount(t *testing.T) {
	f, r := newCheckFixture(t)
	cleanOtherOwner(t, f)
	attachCheckAPNs(t, f.h.srv)
	url := "/devices/" + r.ID
	f.check("PUT", url, map[string]any{"token": strings.Repeat("c5", 32), "enabled": true, "environment": "development"}, 204, nil)
	if res := doJSON(t, f.h, "PUT", checkPath+url, dailyBriefOtherToken, map[string]any{"enabled": false}); res.Code != 204 {
		t.Fatalf("the second account could not disable the device: %d %s", res.Code, res.Body)
	}
	var left int
	if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_devices WHERE id=$1`, r.ID).Scan(&left); err != nil {
		t.Fatal(err)
	}
	if left != 0 {
		t.Fatalf("%d registrations survived on a device that no longer wants alerts", left)
	}
}

// The island is the same story: an activity lives on one device, so the
// account that was signed in before must stop driving it.
func TestActivityBelongsToOneAccountAtATime(t *testing.T) {
	f, r := newCheckFixture(t)
	cleanOtherOwner(t, f)
	attachActivityAPNs(t, f.h.srv, func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(200) })
	var v checkState
	f.check("PUT", "", r, 200, &v)
	f.pinActivity(v.ID, checkActivityTestID, strings.Repeat("a1", 32))

	if res := doJSON(t, f.h, "PUT", checkPath, dailyBriefOtherToken, r); res.Code != 200 {
		t.Fatalf("the second account could not create its own task: %d %s", res.Code, res.Body)
	}
	if res := doJSON(t, f.h, "PUT", checkPath+"/activity", dailyBriefOtherToken, map[string]string{
		"activityId": checkActivityTestID, "checkId": v.ID, "token": strings.Repeat("b2", 32), "environment": "development",
	}); res.Code != 204 {
		t.Fatalf("the second account could not pin the activity: %d %s", res.Code, res.Body)
	}
	activities := func(owner string) int {
		t.Helper()
		var n int
		if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_activities WHERE owner_id=$1`, owner).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	if mine, theirs := activities(f.owner), activities(f.other); mine != 0 || theirs != 1 {
		t.Fatalf("the island is still driven for the previous account: mine=%d theirs=%d", mine, theirs)
	}
}
