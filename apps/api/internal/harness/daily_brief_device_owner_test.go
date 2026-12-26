package harness

import (
	"context"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

// A device belongs to one account at a time. Signing out tries to revoke the
// previous account's registration and that request can fail; a device that now
// signs in as another account must stop receiving the previous account's daily
// briefs — even when the APNs token rotated in between, which the token-keyed
// cleanup cannot see.
func TestBriefDeviceBelongsToOneAccountAtATime(t *testing.T) {
	f := newDailyBriefPostgresFixture(t)
	pushes := 0
	f.h.srv.dailyBrief.push = func(context.Context, dailybrief.Delivery) briefPushOutcome {
		pushes++
		return briefPushOutcome{state: dailybrief.DeliveryAccepted}
	}

	f.request(http.MethodPut, "/schedules/"+dailyBriefTestID, dailyBriefFixtureToken, map[string]any{
		"expectedRevision": 0, "localTime": "09:00", "timeZone": "Asia/Shanghai",
		"destination": "Shanghai", "includeFootprints": false, "notify": true, "enabled": true,
	}, http.StatusOK)
	f.request(http.MethodPut, "/devices/"+evalBriefDeviceID, dailyBriefFixtureToken, map[string]any{
		"token": strings.Repeat("a3", 32), "environment": "development", "enabled": true,
	}, http.StatusNoContent)
	f.clock = f.clock.Add(time.Second)
	f.generate()
	report := f.reports(dailyBriefFixtureToken, 1)[0]
	f.assertOutbox(f.owner, report.ID, dailybrief.DeliveryPending, 0)

	// The same device signs in as another account, with a rotated token.
	change := doJSON(t, f.h, http.MethodPut, dailyBriefPath+"/devices/"+evalBriefDeviceID, dailyBriefOtherToken, map[string]any{
		"token": strings.Repeat("b4", 32), "environment": "development", "enabled": true,
	})
	if change.Code != http.StatusNoContent {
		t.Fatalf("the new account could not register the device: %d %s", change.Code, change.Body)
	}

	var rows, theirs int
	if err := f.db.QueryRow(`SELECT count(*), count(*) FILTER (WHERE owner_id=$2)
 FROM harness.daily_brief_devices WHERE id=$1`, evalBriefDeviceID, f.other).Scan(&rows, &theirs); err != nil {
		t.Fatal(err)
	}
	if rows != 1 || theirs != 1 {
		t.Fatalf("the device is not owned by exactly the new account: rows=%d theirs=%d", rows, theirs)
	}

	// The previous account's brief is no longer deliverable to this device.
	f.deliver()
	f.assertOutbox(f.owner, report.ID, dailybrief.DeliverySkipped, 0)
	if pushes != 0 {
		t.Fatalf("the previous account still pushed to a device that left it: %d", pushes)
	}

	// A delayed revocation from the previous account must not remove the new
	// account's binding.
	f.request(http.MethodPut, "/devices/"+evalBriefDeviceID, dailyBriefFixtureToken, map[string]any{"enabled": false}, http.StatusNoContent)
	if err := f.db.QueryRow(`SELECT count(*) FROM harness.daily_brief_devices WHERE id=$1 AND owner_id=$2`,
		evalBriefDeviceID, f.other).Scan(&theirs); err != nil || theirs != 1 {
		t.Fatalf("a late revocation removed the new account's binding: %d %v", theirs, err)
	}
}
