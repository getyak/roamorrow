package harness

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

// newNearRepeatTask registers a device and a check that wakes every half
// hour, so several wake-ups in a row can say the same thing.
func newNearRepeatTask(t *testing.T) (*dailyBriefPostgresFixture, checkRule, checkState) {
	t.Helper()
	f, r := newCheckFixture(t)
	s := f.h.srv
	attachCheckAPNs(t, s)
	f.check("PUT", "/devices/"+r.ID, map[string]any{"token": strings.Repeat("a3", 32), "enabled": true, "environment": "development"}, 204, nil)
	r.Goal = "晚上赶船，算好最迟出发时间"
	r.Mode, r.Minutes, r.At = "interval", 30, nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)
	if v.Next == nil {
		t.Fatal("the check was never scheduled")
	}
	return f, r, v
}

// nearRepeatWake runs one wake-up at the given moment and returns the result
// row it wrote, the outcome it recorded and the facts the model was shown.
func nearRepeatWake(t *testing.T, f *dailyBriefPostgresFixture, at time.Time, outcome, message string) (string, string, map[string]any) {
	t.Helper()
	s := f.h.srv
	ts, w := newScriptedCheckWorker(t, decisionEvent(t, map[string]string{"outcome": outcome, "message": message, "reason": "the traveler needs this now"}))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	f.clock = at
	c, err := s.claimCheck(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if err = s.runCheck(context.Background(), c); err != nil {
		t.Fatal(err)
	}
	var id, out string
	if err := f.db.QueryRow(`SELECT id::text,outcome FROM harness.companion_check_results WHERE owner_id=$1 ORDER BY occurred_at DESC LIMIT 1`, f.owner).Scan(&id, &out); err != nil {
		t.Fatal(err)
	}
	var facts map[string]any
	select {
	case body := <-w.runBody:
		facts = checkRunFacts(t, body)
	default:
	}
	return id, out, facts
}

// nearRepeatDeliver answers the push that is waiting, with the given outcome.
func nearRepeatDeliver(t *testing.T, f *dailyBriefPostgresFixture, state string) {
	t.Helper()
	s := f.h.srv
	s.checkPush = func(context.Context, dailybrief.Delivery) briefPushOutcome {
		return briefPushOutcome{state: state}
	}
	if err := s.deliverCheck(context.Background()); err != nil {
		t.Fatal(err)
	}
}

func nearRepeatDelivered(t *testing.T, f *dailyBriefPostgresFixture) int {
	t.Helper()
	var n int
	if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_results WHERE owner_id=$1 AND outcome IN ('chat','notify')`, f.owner).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

// The model was told to say a thing it already said "in different words",
// and a copy that only moved a comma is still the same reminder. An alert
// the traveler already received must not come back in new clothes.
func TestARewordedAlertIsNotRaisedTwice(t *testing.T) {
	f, _, v := newNearRepeatTask(t)
	const first = "去码头现在要 25 分钟，最迟 16:55 出发。"
	const again = "去码头现在要 25 分钟，最迟 16:55 出发吧。"

	nearRepeatWake(t, f, *v.Next, "notify", first)
	nearRepeatDeliver(t, f, dailybrief.DeliveryAccepted)
	if _, reason, _ := lastPushAttempt(t, f); reason != checkPushAccepted {
		t.Fatalf("the first alert did not reach a device: %q", reason)
	}

	id, outcome, _ := nearRepeatWake(t, f, v.Next.Add(30*time.Minute), "notify", again)
	if outcome != "quiet" {
		t.Fatalf("a reworded copy of an alert that reached the traveler was sent: %s", outcome)
	}
	if n := nearRepeatDelivered(t, f); n != 1 {
		t.Fatalf("the same advice was delivered %d times", n)
	}
	var pushState string
	if err := f.db.QueryRow(`SELECT push_state FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, id).Scan(&pushState); err != nil {
		t.Fatal(err)
	}
	if pushState != "" {
		t.Fatalf("a second alert was queued: %q", pushState)
	}
	entries := checkTraceEntries(t, f, id)
	if !hasCheckTrace(entries, "decision", "quiet", "the same advice was already delivered 30 minutes ago in other words and its alert was accepted for a device, so nothing was sent again") {
		t.Fatalf("the silence has no recorded reason: %+v", entries)
	}
}

// An alert whose arrival nobody knows may never have been seen, so the advice
// may be sent once more in other words. That one re-send is recorded, and a
// further copy is held back.
func TestAnAlertNobodyKnowsArrivedMayBeSaidOnceMore(t *testing.T) {
	f, _, v := newNearRepeatTask(t)
	const first = "去码头现在要 25 分钟，最迟 16:55 出发。"
	const again = "去码头现在要 25 分钟，最迟 16:55 出发吧。"
	const third = "去码头现在要 25 分钟，最迟 16:55 出发吧！"

	nearRepeatWake(t, f, *v.Next, "notify", first)
	nearRepeatDeliver(t, f, dailybrief.DeliveryUnknown)
	if _, reason, _ := lastPushAttempt(t, f); reason != checkPushUnknown {
		t.Fatalf("the first alert is not recorded as ambiguous: %q", reason)
	}

	id, outcome, facts := nearRepeatWake(t, f, v.Next.Add(30*time.Minute), "notify", again)
	if outcome != "notify" {
		t.Fatalf("the one re-send of an alert nobody knows arrived was held back: %s", outcome)
	}
	if n := nearRepeatDelivered(t, f); n != 2 {
		t.Fatalf("the re-send was not delivered: %d", n)
	}
	entries := checkTraceEntries(t, f, id)
	if !hasCheckTrace(entries, "resend", "notify", "the same advice was sent again in other words 30 minutes after an alert whose arrival is unknown; this is the one re-send the server allows") {
		t.Fatalf("the re-send left no record: %+v", entries)
	}
	said, ok := facts["alreadySaid"].([]any)
	if !ok || len(said) != 1 {
		t.Fatalf("the second wake-up cannot see what it already said: %+v", facts["alreadySaid"])
	}
	entry, _ := said[0].(map[string]any)
	if entry["resendAllowed"] != true {
		t.Fatalf("the model was not told the one re-send is available: %+v", entry)
	}

	// The re-send is ambiguous too, so on its own it would still be worth
	// one more try. The re-send the first alert was allowed is what closes
	// that door: a further copy is held back.
	nearRepeatDeliver(t, f, dailybrief.DeliveryUnknown)
	id, outcome, facts = nearRepeatWake(t, f, v.Next.Add(60*time.Minute), "notify", third)
	if outcome != "quiet" {
		t.Fatalf("a second re-send was let out: %s", outcome)
	}
	if n := nearRepeatDelivered(t, f); n != 2 {
		t.Fatalf("the advice was delivered %d times", n)
	}
	said, ok = facts["alreadySaid"].([]any)
	if !ok || len(said) != 2 {
		t.Fatalf("the third wake-up cannot see what it already said: %+v", facts["alreadySaid"])
	}
	entry, _ = said[1].(map[string]any)
	if entry["resendAllowed"] != false {
		t.Fatalf("the model was offered a re-send that is no longer available: %+v", entry)
	}
	if entries := checkTraceEntries(t, f, id); !hasCheckTrace(entries, "decision", "quiet", "the same advice was already delivered 60 minutes ago in other words and its alert may already have reached a device, so nothing was sent again") {
		t.Fatalf("the silence has no recorded reason: %+v", entries)
	}
}

// A re-computed departure time is the whole point of a check. It must never
// be held back as a rewording of the number it replaces.
func TestAChangedTimeIsNotHeldBackAsARewording(t *testing.T) {
	f, _, v := newNearRepeatTask(t)
	nearRepeatWake(t, f, *v.Next, "notify", "去码头现在要 25 分钟，最迟 16:55 出发。")
	nearRepeatDeliver(t, f, dailybrief.DeliveryAccepted)

	_, outcome, _ := nearRepeatWake(t, f, v.Next.Add(30*time.Minute), "notify", "去码头现在要 30 分钟，最迟 17:10 出发。")
	if outcome != "notify" {
		t.Fatalf("an updated departure time was held back: %s", outcome)
	}
	if n := nearRepeatDelivered(t, f); n != 2 {
		t.Fatalf("the updated advice was not delivered: %d", n)
	}
}

// The guard can only recognize a copy that barely moved. It must recognize
// one, and it must leave anything that says something else alone.
func TestCheckSameAdviceSeparatesACopyFromNews(t *testing.T) {
	same := func(a, b string) bool {
		return checkSameAdvice(normalizeCheckWords(a), normalizeCheckWords(b), checkRepeatSimilar)
	}
	if !same("去码头现在要 25 分钟，最迟 16:55 出发。", "去码头现在要 25 分钟，最迟 16:55 出发吧。") {
		t.Fatal("a copy that gained one word was not recognized")
	}
	if !same("去码头现在要 25 分钟，最迟 16:55 出发。", "去码头现在要 25 分钟，最迟 16:55 出发") {
		t.Fatal("a copy that lost its full stop was not recognized")
	}
	if same("去码头现在要 25 分钟，最迟 16:55 出发。", "去码头现在要 30 分钟，最迟 17:10 出发。") {
		t.Fatal("a changed time was taken for a copy")
	}
	if same("最迟 16:55 出发。", "码头在修路，最迟 16:55 出发。") {
		t.Fatal("a new fact was taken for a copy")
	}
	if same("去码头现在要 25 分钟，最迟 16:55 出发。", "去车站现在要 25 分钟，最迟 16:55 出发。") {
		t.Fatal("a different destination was taken for a copy")
	}
	if same("去码头现在要 25 分钟，最迟 16:55 出发，别忘了带行李。", "去码头现在要 25 分钟，最迟 16:56 出发，别忘了带行李。") {
		t.Fatal("a deadline that moved by one minute was taken for a copy")
	}
}
