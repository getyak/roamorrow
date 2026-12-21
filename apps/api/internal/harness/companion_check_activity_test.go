package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"regexp"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

const checkActivityTestID = "6f1b0a52-2c74-4f0e-9a1a-1f4a5d0c7b31"

type activityPush struct {
	topic, pushType, token string
	body                   map[string]any
}

func attachActivityAPNs(t *testing.T, s *Server, respond func(http.ResponseWriter, *http.Request)) *[]activityPush {
	t.Helper()
	var seen []activityPush
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		raw, _ := io.ReadAll(req.Body)
		var body map[string]any
		_ = json.Unmarshal(raw, &body)
		seen = append(seen, activityPush{
			topic: req.Header.Get("apns-topic"), pushType: req.Header.Get("apns-push-type"),
			token: strings.TrimPrefix(req.URL.Path, "/3/device/"), body: body,
		})
		respond(w, req)
	}))
	t.Cleanup(ts.Close)
	apns := &briefAPNs{developmentURL: ts.URL, client: ts.Client(), topic: "com.solocompass.app",
		providerToken: func() (string, error) { return "mock", nil }}
	s.checkActivityPush = apns.sendActivity
	return &seen
}

func (f *dailyBriefPostgresFixture) mutateCheck(id string, change func(*checkState)) {
	f.t.Helper()
	s := f.h.srv
	var blob []byte
	if err := f.db.QueryRow(`SELECT settings_enc FROM harness.companion_checks WHERE owner_id=$1 AND id=$2`, f.owner, id).Scan(&blob); err != nil {
		f.t.Fatal(err)
	}
	item, err := s.openCheck(f.owner, id, blob)
	if err != nil {
		f.t.Fatal(err)
	}
	change(&item)
	item.Revision++
	blob, err = s.sealCheck(f.owner, item)
	if err != nil {
		f.t.Fatal(err)
	}
	if _, err := f.db.Exec(`UPDATE harness.companion_checks SET settings_enc=$1,revision=revision+1 WHERE owner_id=$2 AND id=$3`, blob, f.owner, id); err != nil {
		f.t.Fatal(err)
	}
}

func (f *dailyBriefPostgresFixture) reconcile() {
	f.t.Helper()
	err := f.h.srv.reconcileCheckActivity(context.Background())
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		f.t.Fatal(err)
	}
}

func (f *dailyBriefPostgresFixture) pinActivity(checkID, activityID, token string) {
	f.t.Helper()
	f.check("PUT", "/activity", map[string]string{
		"activityId": activityID, "checkId": checkID, "token": token, "environment": "development",
	}, 204, nil)
}

func activityEvent(t *testing.T, push activityPush) (string, map[string]any) {
	t.Helper()
	aps, _ := push.body["aps"].(map[string]any)
	if aps == nil {
		t.Fatalf("no aps in %v", push.body)
	}
	event, _ := aps["event"].(string)
	state, _ := aps["content-state"].(map[string]any)
	return event, state
}

// The island must follow the task while the app is closed: a reschedule moves
// the countdown, and a task that is switched off takes the island down.
func TestCheckActivityFollowsTheTask(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	seen := attachActivityAPNs(t, s, func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(200) })
	var v checkState
	f.check("PUT", "", r, 200, &v)
	f.pinActivity(v.ID, checkActivityTestID, strings.Repeat("a1", 32))

	// The device rendered this time itself when it started the activity.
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
		t.Fatalf("reschedule must reach the island: %+v", *seen)
	}
	push := (*seen)[0]
	if push.pushType != "liveactivity" || push.topic != "com.solocompass.app.push-type.liveactivity" {
		t.Fatalf("wrong routing: %s %s", push.pushType, push.topic)
	}
	event, state := activityEvent(t, push)
	if event != "update" {
		t.Fatalf("event = %q", event)
	}
	want := float64(later.UTC().Unix() - appleReferenceEpoch)
	if got, _ := state["checkDate"].(float64); got != want {
		t.Fatalf("checkDate = %v, want %v", got, want)
	}
	if got, _ := state["contextID"].(string); got != "check-"+v.ID {
		t.Fatalf("contextID = %q", got)
	}
	aps := push.body["aps"].(map[string]any)
	if stale, _ := aps["stale-date"].(float64); stale != float64(later.UTC().Unix()) {
		t.Fatalf("stale-date = %v", aps["stale-date"])
	}

	// Nothing changed again: still no second push.
	f.reconcile()
	if len(*seen) != 1 {
		t.Fatalf("duplicate push: %+v", *seen)
	}

	off := edited
	off.Revision = v.Revision + 1
	off.Enabled = false
	f.check("PUT", "", off, 200, nil)
	f.reconcile()
	if len(*seen) != 2 {
		t.Fatalf("a switched-off task must end the island: %+v", *seen)
	}
	if event, _ := activityEvent(t, (*seen)[1]); event != "end" {
		t.Fatalf("event = %q", event)
	}
}

// Every way the traveler makes a task stop matter must also stop the island.
func TestCheckActivityEndsWhenTheTaskStopsMattering(t *testing.T) {
	for _, scenario := range []string{"muted", "resolved", "deleted", "passed", "far"} {
		t.Run(scenario, func(t *testing.T) {
			f, r := newCheckFixture(t)
			s := f.h.srv
			seen := attachActivityAPNs(t, s, func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(200) })
			var v checkState
			f.check("PUT", "", r, 200, &v)
			f.pinActivity(v.ID, checkActivityTestID, strings.Repeat("b2", 32))
			f.reconcile()
			if len(*seen) != 0 {
				t.Fatalf("unexpected push: %+v", *seen)
			}
			switch scenario {
			case "muted":
				until := f.clock.Add(6 * time.Hour)
				f.mutateCheck(v.ID, func(item *checkState) { item.MutedUntil = &until })
			case "resolved":
				at := f.clock
				f.mutateCheck(v.ID, func(item *checkState) { item.Resolved = &at; item.Resolution = "done" })
			case "deleted":
				f.check("DELETE", "/"+v.ID, map[string]int64{"revision": v.Revision}, 204, nil)
			case "passed":
				f.clock = v.Next.Add(time.Minute)
			case "far":
				far := f.clock.Add(9 * time.Hour)
				edited := v.checkRule
				edited.At = &far
				f.check("PUT", "", edited, 200, nil)
			}
			f.reconcile()
			if len(*seen) != 1 {
				t.Fatalf("%s must reach the island: %+v", scenario, *seen)
			}
			if event, _ := activityEvent(t, (*seen)[0]); event != "end" {
				t.Fatalf("%s: event = %q", scenario, event)
			}
		})
	}
}

// A dead activity token must not be retried forever, and a token can never
// stay bound to two accounts.
func TestCheckActivityTokenBinding(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	seen := attachActivityAPNs(t, s, func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(410)
	})
	var v checkState
	f.check("PUT", "", r, 200, &v)
	token := strings.Repeat("c3", 32)
	f.pinActivity(v.ID, checkActivityTestID, token)
	f.pinActivity(v.ID, checkActivityTestID, token)
	var rows int
	if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_activities WHERE owner_id=$1`, f.owner).Scan(&rows); err != nil {
		t.Fatal(err)
	}
	if rows != 1 {
		t.Fatalf("re-registering the same activity must not fork it: %d", rows)
	}
	// A task this account does not own cannot be pinned.
	f.check("PUT", "/activity", map[string]string{
		"activityId": "9c2f5a10-3a1e-4a55-9d1e-0f2b7c6d4e88", "checkId": "11111111-2222-3333-4444-555555555555",
		"token": strings.Repeat("d4", 32), "environment": "development",
	}, 409, nil)

	later := v.Next.Add(30 * time.Minute)
	edited := v.checkRule
	edited.At = &later
	f.check("PUT", "", edited, 200, nil)
	f.reconcile()
	if len(*seen) != 1 {
		t.Fatalf("dead token must be tried once: %+v", *seen)
	}
	if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_activities WHERE owner_id=$1`, f.owner).Scan(&rows); err != nil {
		t.Fatal(err)
	}
	if rows != 0 {
		t.Fatalf("a dead token must be forgotten, got %d rows", rows)
	}

	// Unregistering is explicit and needs no push.
	f.pinActivity(v.ID, checkActivityTestID, strings.Repeat("e5", 32))
	f.check("POST", "/activity/unregister", map[string]string{"activityId": checkActivityTestID}, 204, nil)
	if err := f.db.QueryRow(`SELECT count(*) FROM harness.companion_check_activities WHERE owner_id=$1`, f.owner).Scan(&rows); err != nil {
		t.Fatal(err)
	}
	if rows != 0 {
		t.Fatalf("unregister left %d rows", rows)
	}
}

// checkActivityAhead lists keys the server may send before the client ships
// them. Swift ignores unknown keys, so this is safe; keep the list justified.
// Empty now that the island carries checkReminder.
var checkActivityAhead = map[string]bool{}

var swiftStateProperty = regexp.MustCompile(`(?m)^\s*public (?:private\(set\) )?var (\w+): ([^\s={]+)`)

// The system decodes a live-activity update with the app's own Codable
// conformance, so a required key the server stops sending would silently leave
// the island on the old time. Guard the shape against the Swift source.
func TestCheckActivityStateShape(t *testing.T) {
	raw, err := os.ReadFile("../../../ios/SoloCompass/Shared/SoloCompassActivityAttributes.swift")
	if err != nil {
		t.Skip("iOS sources unavailable:", err)
	}
	source := string(raw)
	start := strings.Index(source, "public struct SoloCompassActivityState")
	if start < 0 {
		t.Fatal("SoloCompassActivityState not found")
	}
	end := strings.Index(source[start:], "\n}\n")
	if end < 0 {
		t.Fatal("unterminated SoloCompassActivityState")
	}
	body := source[start : start+end]
	required, defined := map[string]bool{}, map[string]bool{}
	for _, m := range swiftStateProperty.FindAllStringSubmatch(body, -1) {
		defined[m[1]] = true
		if strings.Contains(m[2], "?") {
			continue // Optional keys decode as nil when absent.
		}
		required[m[1]] = true
	}
	if len(required) < 20 {
		t.Fatalf("parsed only %d properties from the Swift state", len(required))
	}
	encoded, err := json.Marshal(newCheckActivityState("x", time.Unix(0, 0), true, true))
	if err != nil {
		t.Fatal(err)
	}
	var sent map[string]any
	if err := json.Unmarshal(encoded, &sent); err != nil {
		t.Fatal(err)
	}
	var missing []string
	for name := range required {
		if _, ok := sent[name]; !ok {
			missing = append(missing, name)
		}
	}
	sort.Strings(missing)
	if len(missing) > 0 {
		t.Fatalf("server state is missing keys Swift requires: %v", missing)
	}
	var unknown []string
	for name := range sent {
		if !defined[name] && !checkActivityAhead[name] {
			unknown = append(unknown, name)
		}
	}
	sort.Strings(unknown)
	if len(unknown) > 0 {
		t.Fatalf("server sends keys the island does not define: %v", unknown)
	}
	if !dailybrief.ValidID(checkActivityTestID) {
		t.Fatal("test activity id must be a uuid")
	}
}

func TestStableActivityYieldsToOtherTasksAndWakesAtDeadline(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	seen := attachActivityAPNs(t, s, func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(200) })
	var first, second checkState
	f.check("PUT", "", r, 200, &first)
	f.pinActivity(first.ID, checkActivityTestID, strings.Repeat("11", 32))
	f.reconcile()
	idle := func() {
		t.Helper()
		if err := s.reconcileCheckActivity(context.Background()); !errors.Is(err, sql.ErrNoRows) {
			t.Fatalf("stable activity reclaimed immediately: %v", err)
		}
	}
	idle()
	f.clock = f.clock.Add(time.Second)
	r.ID = checkSiblingID
	f.check("PUT", "", r, 200, &second)
	f.pinActivity(second.ID, "9c2f5a10-3a1e-4a55-9d1e-0f2b7c6d4e88", strings.Repeat("22", 32))
	f.check("DELETE", "/"+second.ID, map[string]int64{"revision": second.Revision}, 204, nil)
	f.reconcile()
	if len(*seen) != 1 || (*seen)[0].token != strings.Repeat("22", 32) {
		t.Fatal("older stable activity starved the deleted task")
	}
	idle()
	f.clock = *first.Next
	f.reconcile()
	if len(*seen) != 2 {
		t.Fatal("countdown did not end at the deadline")
	}
	idle()
}

func TestLateActivityFailureCannotDeleteRotatedToken(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	var v checkState
	f.check("PUT", "", r, 200, &v)
	s.checkActivityPush = func(context.Context, checkActivityDelivery) briefPushOutcome {
		f.pinActivity(v.ID, checkActivityTestID, strings.Repeat("22", 32))
		return briefPushOutcome{state: dailybrief.DeliveryFailed}
	}
	f.pinActivity(v.ID, checkActivityTestID, strings.Repeat("11", 32))
	later := v.Next.Add(30 * time.Minute)
	edit := v.checkRule
	edit.At = &later
	f.check("PUT", "", edit, 200, nil)
	f.reconcile()
	var count int
	if err := f.db.QueryRow("SELECT count(*) FROM harness.companion_check_activities WHERE owner_id=$1 AND NOT ended", f.owner).Scan(&count); err != nil || count != 1 {
		t.Fatalf("lost the new registration: %d %v", count, err)
	}
}
