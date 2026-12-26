package harness

import (
	"context"
	"net/http"
	"strings"
	"testing"
	"time"
)

// A fixed reminder is the traveler own promise and never carries a "not
// today". Turning a muted task into one must drop the mute instead of leaving
// the app a button the server would ignore.
func TestTurningATaskIntoAFixedReminderDropsTheMute(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != r.ID {
		t.Fatalf("claim: %v %s", err, c.Item.ID)
	}
	if err = s.finishCheck(ctx, c, checkDecision{Outcome: "chat", Message: "行李还在前台。"}); err != nil {
		t.Fatal(err)
	}
	f.check("PUT", "/feedback/"+c.Lease, map[string]string{"choice": "mute_today"}, 204, nil)

	muted, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil || muted.MutedUntil == nil || !muted.MutedUntil.After(f.clock) {
		t.Fatalf("the task was not muted: %v %+v", err, muted)
	}

	// The traveler edits the task into an unconditional reminder.
	edited := muted.checkRule
	edited.Revision = muted.Revision
	edited.Reminder = true
	edited.Mode = "once"
	at := f.clock.Add(2 * time.Hour)
	edited.At = &at
	var after checkState
	f.check("PUT", "", edited, 200, &after)
	if !after.Reminder {
		t.Fatalf("the edit did not make a fixed reminder: %+v", after)
	}
	if after.MutedUntil != nil {
		t.Fatalf("a fixed reminder inherited the mute: %+v", after.MutedUntil)
	}
	stored, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil || stored.MutedUntil != nil {
		t.Fatalf("the stored reminder still carries the mute: %v %+v", err, stored.MutedUntil)
	}
}

// A mute left on a fixed reminder by an older build is cleared by the undo,
// so the app never shows a button that does nothing. Nothing else about the
// reminder moves.
func TestUnmuteClearsAMuteAFixedReminderStillCarries(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Reminder = true
	var v checkState
	f.check("PUT", "", r, 200, &v)
	until := f.clock.Add(6 * time.Hour)
	f.mutateCheck(v.ID, func(item *checkState) { item.MutedUntil = &until })
	before, err := s.readCheck(ctx, f.owner, v.ID)
	if err != nil || before.MutedUntil == nil {
		t.Fatalf("the legacy mute was not written: %v %+v", err, before)
	}

	f.check("POST", "/unmute", map[string]string{"conversation": r.Conversation}, 204, nil)

	after, err := s.readCheck(ctx, f.owner, v.ID)
	if err != nil {
		t.Fatal(err)
	}
	if after.MutedUntil != nil {
		t.Fatalf("the reminder still carries a mute: %+v", after.MutedUntil)
	}
	if after.Revision != before.Revision+1 {
		t.Fatalf("the state changed without one revision: %d -> %d", before.Revision, after.Revision)
	}
	if !after.Enabled || after.Next == nil || !after.Next.Equal(*before.Next) {
		t.Fatalf("clearing the mute moved the reminder: %+v", after)
	}

	// A reminder that never had a mute is still left exactly as it is.
	f.check("POST", "/unmute", map[string]string{"conversation": r.Conversation}, 204, nil)
	again, err := s.readCheck(ctx, f.owner, v.ID)
	if err != nil || again.Revision != after.Revision || again.MutedUntil != nil {
		t.Fatalf("a second undo changed the reminder: %v %+v", err, again)
	}
}

// The island must not hide a countdown for a mute a fixed reminder never
// should have carried, while a discretionary task still loses its island the
// moment the traveler says "not today".
func TestTheIslandOfAFixedReminderIgnoresAMute(t *testing.T) {
	for _, scenario := range []string{"reminder", "discretionary"} {
		t.Run(scenario, func(t *testing.T) {
			f, r := newCheckFixture(t)
			s := f.h.srv
			seen := attachActivityAPNs(t, s, func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(200) })
			r.Reminder = scenario == "reminder"
			at := f.clock.Add(time.Hour)
			r.At = &at
			var v checkState
			f.check("PUT", "", r, 200, &v)
			f.pinActivity(v.ID, checkActivityTestID, strings.Repeat("f6", 32))
			f.reconcile()
			if len(*seen) != 0 {
				t.Fatalf("unexpected push: %+v", *seen)
			}
			until := f.clock.Add(6 * time.Hour)
			f.mutateCheck(v.ID, func(item *checkState) { item.MutedUntil = &until })
			f.reconcile()
			switch scenario {
			case "reminder":
				if len(*seen) != 0 {
					t.Fatalf("a stale mute took the reminder island down: %+v", *seen)
				}
			case "discretionary":
				if len(*seen) != 1 {
					t.Fatalf("the muted task kept its island: %+v", *seen)
				}
				if event, _ := activityEvent(t, (*seen)[0]); event != "end" {
					t.Fatalf("event = %q", event)
				}
			}
		})
	}
}

// A stale mute may never turn a fixed reminder into a note: the reminder is
// the traveler's own request. It is recorded as a local reminder, which is
// how a fixed reminder reaches the device that created it.
func TestAMuteOnAFixedReminderNeverWithholdsItsAlert(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Reminder = true
	var v checkState
	f.check("PUT", "", r, 200, &v)
	until := f.clock.Add(6 * time.Hour)
	f.mutateCheck(v.ID, func(item *checkState) { item.MutedUntil = &until })

	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != r.ID {
		t.Fatalf("claim: %v %s", err, c.Item.ID)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	var outcome, reason string
	var local bool
	if err = f.db.QueryRow("SELECT outcome,push_reason,local_reminder FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2", f.owner, c.Lease).Scan(&outcome, &reason, &local); err != nil {
		t.Fatal(err)
	}
	if outcome != "notify" {
		t.Fatalf("the stale mute downgraded the reminder: %s %s", outcome, reason)
	}
	if reason == checkPushMutedToday {
		t.Fatalf("the reminder was recorded as muted: %s", reason)
	}
	if !local {
		t.Fatal("a fixed reminder must be recorded as the traveler's own local reminder")
	}
}
