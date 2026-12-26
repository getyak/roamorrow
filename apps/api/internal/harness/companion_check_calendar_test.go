package harness

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"
)

// seedCheckCalendar gives the fixture owner a Google connection that may read
// the calendar. It writes through the server's own store: the Postgres fixture
// swaps that one, so a helper that seeded the in-memory store would write to a
// database the wake-up never reads.
func seedCheckCalendar(t *testing.T, f *dailyBriefPostgresFixture, consent bool) {
	t.Helper()
	store := f.h.srv.store
	if err := store.SaveProfile(context.Background(), Profile{UserID: f.owner, AIContextConsent: consent}); err != nil {
		t.Fatal(err)
	}
	sealed, err := f.h.srv.crypto.SealToken(f.owner, purposeAccess, []byte("calendar-access"))
	if err != nil {
		t.Fatal(err)
	}
	if err := store.ReplaceConnection(context.Background(), f.owner, 0, StoredTokens{
		AccessEnc: sealed, RefreshEnc: []byte{}, TokenType: "Bearer", GoogleSubject: "check-calendar",
		ExpiresAt: time.Date(2026, 12, 22, 0, 0, 0, 0, time.UTC), Scopes: []string{ScopeCalendarReadonly},
	}); err != nil {
		t.Fatal(err)
	}
}

// checkRunFacts reads the facts the host sent with one wake-up.
func checkRunFacts(t *testing.T, body string) map[string]any {
	t.Helper()
	var req struct {
		Messages []struct {
			Role    string `json:"role"`
			Content string `json:"content"`
		} `json:"messages"`
	}
	if err := json.Unmarshal([]byte(body), &req); err != nil || len(req.Messages) == 0 {
		t.Fatalf("unreadable run body: %v %s", err, body)
	}
	var out map[string]any
	if err := json.Unmarshal([]byte(req.Messages[0].Content), &out); err != nil {
		t.Fatalf("unreadable facts: %v %s", err, req.Messages[0].Content)
	}
	return out
}

// quietWakeUp is a decision that says nothing, so a test about what a wake-up
// could see never depends on what it chose to say.
func quietWakeUp(t *testing.T) string {
	t.Helper()
	raw, err := json.Marshal(map[string]string{"outcome": "quiet", "reason": "nothing to add"})
	if err != nil {
		t.Fatal(err)
	}
	return completeEvent(string(raw))
}

func calendarEntry(id, summary string, start, end time.Time) CalendarEvent {
	return CalendarEvent{
		ID: id, Summary: summary, Start: start.Format(time.RFC3339), End: end.Format(time.RFC3339),
		Provenance: "google_calendar",
	}
}

// runOneCalendarWakeUp schedules one check, makes it due and runs it against a
// scripted worker, returning the facts the wake-up was given and the moment it
// ran at.
func runOneCalendarWakeUp(t *testing.T, f *dailyBriefPostgresFixture, r checkRule) (map[string]any, time.Time) {
	t.Helper()
	s := f.h.srv
	var v checkState
	f.check("PUT", "", r, 200, &v)
	if v.Next == nil {
		t.Fatal("the check was never scheduled")
	}
	f.clock = *v.Next
	ts, worker := newScriptedCheckWorker(t, quietWakeUp(t))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	c, err := s.claimCheck(context.Background())
	if err != nil {
		t.Fatalf("claim: %v", err)
	}
	if err = s.runCheck(context.Background(), c); err != nil {
		t.Fatalf("run: %v", err)
	}
	return checkRunFacts(t, <-worker.runBody), f.clock
}

// Yesterday ended late. A morning or an evening check must be able to see that
// the traveler got back late, must still see what is still to come, and must
// never see more history than yesterday.
func TestWakeUpSeesTheLateReturnFromYesterday(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	seedCheckCalendar(t, f, true)
	r.Calendar = true
	var v checkState
	f.check("PUT", "", r, 200, &v)
	if v.Next == nil {
		t.Fatal("the check was never scheduled")
	}
	now := *v.Next
	f.clock = now

	zone, err := time.LoadLocation("Asia/Shanghai")
	if err != nil {
		t.Fatal(err)
	}
	lateStart := time.Date(2026, 12, 20, 22, 30, 0, 0, zone)
	lateEnd := time.Date(2026, 12, 20, 23, 50, 0, 0, zone)
	middayStart := time.Date(2026, 12, 21, 19, 0, 0, 0, zone)
	middayEnd := time.Date(2026, 12, 21, 20, 0, 0, 0, zone)
	spanningStart, spanningEnd := now.Add(-30*time.Minute).In(zone), now.Add(30*time.Minute).In(zone)
	oldStart := time.Date(2026, 12, 19, 22, 0, 0, 0, zone)
	oldEnd := time.Date(2026, 12, 19, 23, 0, 0, 0, zone)
	f.h.google.events = []CalendarEvent{
		calendarEntry("late", "PRIVATE late return sentinel", lateStart, lateEnd),
		calendarEntry("midday", "PRIVATE midday errand sentinel", middayStart, middayEnd),
		calendarEntry("spanning", "PRIVATE in progress sentinel", spanningStart, spanningEnd),
		calendarEntry("old", "PRIVATE old sentinel", oldStart, oldEnd),
	}

	ts, worker := newScriptedCheckWorker(t, quietWakeUp(t))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	c, err := s.claimCheck(context.Background())
	if err != nil {
		t.Fatalf("claim: %v", err)
	}
	if err = s.runCheck(context.Background(), c); err != nil {
		t.Fatalf("run: %v", err)
	}
	body := <-worker.runBody
	facts := checkRunFacts(t, body)

	recent, ok := facts["recentBusyWindows"].([]any)
	if !ok || len(recent) != 1 {
		t.Fatalf("the wake-up did not see exactly the one entry that already ended: %+v", facts["recentBusyWindows"])
	}
	entry, _ := recent[0].(map[string]any)
	if entry["start"] != lateStart.Format(time.RFC3339) || entry["end"] != lateEnd.Format(time.RFC3339) {
		t.Fatalf("the wrong entry was reported as finished: %+v", entry)
	}
	if want := float64(int(now.Sub(lateEnd).Minutes())); entry["endedAgoMinutes"] != want {
		t.Fatalf("the wake-up cannot tell how long ago it ended: %+v", entry)
	}

	upcoming, ok := facts["upcomingBusyWindows"].([]any)
	if !ok || len(upcoming) != 2 {
		t.Fatalf("what is still to come was not reported once each: %+v", facts["upcomingBusyWindows"])
	}
	starts := map[string]bool{}
	for _, raw := range upcoming {
		slot, _ := raw.(map[string]any)
		text, _ := slot["start"].(string)
		starts[text] = true
	}
	if !starts[middayStart.Format(time.RFC3339)] || !starts[spanningStart.Format(time.RFC3339)] {
		t.Fatalf("the midday errand or the entry in progress is missing: %+v", upcoming)
	}
	if starts[lateStart.Format(time.RFC3339)] || starts[oldStart.Format(time.RFC3339)] {
		t.Fatalf("a finished entry was reported as still to come: %+v", upcoming)
	}

	coverage, _ := facts["calendarCoverage"].(map[string]any)
	local := now.In(zone)
	recentFrom := time.Date(local.Year(), local.Month(), local.Day()-1, 0, 0, 0, 0, zone)
	if coverage["recentFrom"] != recentFrom.Format(time.RFC3339) {
		t.Fatalf("the lookback does not start at yesterday in the traveler's own zone: %+v", coverage)
	}
	if coverage["upcomingTo"] != now.AddDate(0, 0, 2).In(zone).Format(time.RFC3339) {
		t.Fatalf("the forward window changed: %+v", coverage)
	}
	if coverage["recentPartial"] != false || coverage["upcomingPartial"] != false {
		t.Fatalf("a complete list was labelled partial: %+v", coverage)
	}

	f.h.google.mu.Lock()
	calls := f.h.google.listCalls
	windows := append([][2]time.Time(nil), f.h.google.windows...)
	f.h.google.mu.Unlock()
	if calls != 2 || len(windows) != 2 {
		t.Fatalf("expected exactly two bounded reads, got %d: %+v", calls, windows)
	}
	if !windows[0][0].Equal(now) || !windows[0][1].Equal(now.AddDate(0, 0, 2)) {
		t.Fatalf("the forward read is no longer the window it always was: %+v", windows[0])
	}
	if !windows[1][0].Equal(recentFrom) || !windows[1][1].Equal(now) {
		t.Fatalf("the lookback read is not bounded to yesterday: %+v", windows[1])
	}

	if strings.Contains(body, "PRIVATE") {
		t.Fatal("a calendar title reached the prompt")
	}
}

// A check the traveler did not allow to read the calendar must not read it,
// even when a connection with that scope exists.
func TestCheckWithoutCalendarNeverReadsGoogle(t *testing.T) {
	f, r := newCheckFixture(t)
	seedCheckCalendar(t, f, true)
	facts, _ := runOneCalendarWakeUp(t, f, r)
	for _, key := range []string{"upcomingBusyWindows", "recentBusyWindows", "calendarCoverage"} {
		if _, ok := facts[key]; ok {
			t.Fatalf("a check that may not read the calendar was given %s: %+v", key, facts[key])
		}
	}
	f.h.google.mu.Lock()
	calls := f.h.google.listCalls
	f.h.google.mu.Unlock()
	if calls != 0 {
		t.Fatalf("the calendar was read %d times without permission", calls)
	}
}

// Consent is the gate, not the connection: a check that may read the calendar
// reads nothing and delivers nothing when consent is missing.
func TestCalendarCheckDeliversNothingWithoutConsent(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	seedCheckCalendar(t, f, false)
	r.Calendar = true
	var v checkState
	f.check("PUT", "", r, 200, &v)
	if v.Next == nil {
		t.Fatal("the check was never scheduled")
	}
	f.clock = *v.Next
	ts, _ := newScriptedCheckWorker(t, quietWakeUp(t))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	c, err := s.claimCheck(context.Background())
	if err != nil {
		t.Fatalf("claim: %v", err)
	}
	if err = s.runCheck(context.Background(), c); err == nil {
		t.Fatal("a check that may read the calendar ran without the traveler's consent")
	}
	f.h.google.mu.Lock()
	calls := f.h.google.listCalls
	f.h.google.mu.Unlock()
	if calls != 0 {
		t.Fatalf("the calendar was read %d times without consent", calls)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 0 {
		t.Fatalf("something was delivered anyway: %+v", feed.Messages)
	}
}

// A list that hit the provider cap is labelled, never presented as the whole
// of yesterday.
func TestCalendarCoverageSaysWhenAListWasCapped(t *testing.T) {
	f, r := newCheckFixture(t)
	seedCheckCalendar(t, f, true)
	r.Calendar = true
	zone, err := time.LoadLocation("Asia/Shanghai")
	if err != nil {
		t.Fatal(err)
	}
	base := time.Date(2026, 12, 20, 12, 0, 0, 0, zone)
	events := make([]CalendarEvent, 0, maxCalendarEvents)
	for i := 0; i < maxCalendarEvents; i++ {
		start := base.Add(time.Duration(i) * 30 * time.Minute)
		events = append(events, calendarEntry(fmt.Sprintf("entry-%02d", i), "PRIVATE sentinel", start, start.Add(20*time.Minute)))
	}
	f.h.google.events = events

	facts, _ := runOneCalendarWakeUp(t, f, r)
	coverage, _ := facts["calendarCoverage"].(map[string]any)
	if coverage["recentPartial"] != true {
		t.Fatalf("a capped list was presented as complete: %+v", coverage)
	}
	if recent, _ := facts["recentBusyWindows"].([]any); len(recent) != maxCalendarEvents {
		t.Fatalf("finished entries were dropped: %d", len(recent))
	}
}
