package harness

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"testing"
	"time"
)

// The promises a task list makes: pausing can be undone, cancelling is final,
// two devices cannot both win, and moving one check does not move the
// recurrence it belongs to.
func TestCompanionCheckPauseResumeCancelAndTemporaryMove(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Mode = "daily"
	r.Clock = "09:00"
	r.At = nil
	// Each response needs its own value: an omitted field would otherwise
	// leave the previous answer in place.
	var created, pausedState, resumedState checkState
	f.check("PUT", "", r, 200, &created)
	daily := *created.Next

	// Paused, the task stops waking.
	paused := created.checkRule
	paused.Enabled = false
	f.check("PUT", "", paused, 200, &pausedState)
	if pausedState.Next != nil || pausedState.Enabled {
		t.Fatalf("a paused check still wakes: %+v", pausedState)
	}

	// A second device holding the older revision loses, and its write is
	// refused rather than silently overwriting the newer one.
	stale := paused
	stale.Revision = created.Revision
	stale.Enabled = true
	f.check("PUT", "", stale, 409, nil)

	// Resuming restores the same daily time.
	resumed := pausedState.checkRule
	resumed.Enabled = true
	f.check("PUT", "", resumed, 200, &resumedState)
	if resumedState.Next == nil || !resumedState.Next.Equal(daily) {
		t.Fatalf("resume changed the schedule: %v, want %v", resumedState.Next, daily)
	}

	// A temporary move moves this check, not the recurrence behind it. The
	// wake-up happens at the daily time, so the recurrence already points at
	// tomorrow and the extra check has to fit before it.
	ts, _ := newScriptedCheckWorker(t, completeEvent(`{"outcome":"later","recheck":"2026-12-22T10:00:00+08:00"}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	moved := f.tick(daily)
	if moved.Base == nil || moved.Base.Sub(daily) != 24*time.Hour {
		t.Fatalf("the daily recurrence moved: %v, want %v", moved.Base, daily.Add(24*time.Hour))
	}
	if moved.Next == nil || !moved.Next.After(daily) || !moved.Next.Before(*moved.Base) {
		t.Fatalf("the temporary move did not happen: next %v base %v", moved.Next, moved.Base)
	}

	// Once that extra check has run, the daily time is back.
	quiet, _ := newScriptedCheckWorker(t, completeEvent(`{"outcome":"quiet"}`))
	s.cfg.DailyBriefWorkerURL = quiet.URL
	back := f.tick(*moved.Next)
	if back.Next == nil || !back.Next.Equal(*moved.Base) {
		t.Fatalf("the recurrence did not come back: %v, want %v", back.Next, moved.Base)
	}

	// Cancelling is final: nothing wakes again.
	f.check("DELETE", "/"+r.ID, map[string]int64{"revision": back.Revision}, 204, nil)
	f.clock = *back.Next
	if _, e := s.claimCheck(ctx); !errors.Is(e, sql.ErrNoRows) {
		t.Fatalf("a cancelled check woke up: %v", e)
	}
}
