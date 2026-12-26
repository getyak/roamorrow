package harness

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// checkTraceEntries reads back the tool trace one wake-up left behind.
func checkTraceEntries(t *testing.T, f *dailyBriefPostgresFixture, lease string) []checkTraceEntry {
	t.Helper()
	var trace []byte
	if err := f.db.QueryRow(`SELECT trace_enc FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, lease).Scan(&trace); err != nil {
		t.Fatal(err)
	}
	plain, err := f.h.srv.crypto.Open(TokenAAD(f.owner, "check-trace/"+lease), trace)
	if err != nil {
		t.Fatal(err)
	}
	var entries []checkTraceEntry
	if err = json.Unmarshal(plain, &entries); err != nil {
		t.Fatal(err)
	}
	return entries
}

func hasCheckTrace(entries []checkTraceEntry, name, status, detail string) bool {
	for _, entry := range entries {
		if entry.Name == name && entry.Status == status && entry.Detail == detail {
			return true
		}
	}
	return false
}

// A decision taken on an older version of a task never overwrites what the
// traveler just changed in the app.
func TestCheckEditOnAnOlderRevisionIsRefused(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Goal = "提醒我去酒店前台取寄存行李"
	r.Mode = "daily"
	r.Clock = "18:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	// The traveler rewrites the goal while the model is still deciding.
	edited := v.checkRule
	edited.Goal = "行李改到 19:00 再取"
	var after checkState
	f.check("PUT", "", edited, 200, &after)

	read := v.Revision
	if _, err := s.applyCheckChange(ctx, f.owner, r.Conversation, checkGoalChange{ID: r.ID, Action: checkActionResolve, Reason: "模型看到的旧版本", Revision: &read}, false); !errors.Is(err, errCheckStale) {
		t.Fatalf("an edit decided on an older version was not refused: %v", err)
	}
	stored, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil {
		t.Fatal(err)
	}
	if stored.Goal != edited.Goal || stored.Resolved != nil || !stored.Enabled || stored.Revision != after.Revision {
		t.Fatalf("the traveler's own edit did not survive: %+v", stored)
	}

	// The same change lands once it carries the version that exists now.
	current := stored.Revision
	resolved, err := s.applyCheckChange(ctx, f.owner, r.Conversation, checkGoalChange{ID: r.ID, Action: checkActionResolve, Reason: "旅行者说行李已经拿了", Revision: &current}, false)
	if err != nil || resolved.Resolved == nil || resolved.Enabled {
		t.Fatalf("the current revision was not accepted: %v %+v", err, resolved)
	}
}

// Inside one wake-up the model recovers from a stale answer: nothing is
// written on the version it read first, and the retry with what it reads
// again lands.
func TestCompanionCheckRereadsAfterAStaleEdit(t *testing.T) {
	f, running := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	running.Goal = "晚上赶船，算好最迟出发时间"
	running.Mode = "daily"
	running.Clock = "17:00"
	running.At = nil
	running.Reminder = false
	var runner checkState
	f.check("PUT", "", running, 200, &runner)

	errand := running
	errand.ID = checkSiblingID
	errand.Revision = 0
	errand.Goal = "提醒我去酒店前台取寄存行李"
	errand.Clock = "18:00"
	var bag checkState
	f.check("PUT", "", errand, 200, &bag)

	read := bag.Revision
	edited := bag.checkRule
	edited.Goal = "行李改到 19:00 再取"
	editErr := make(chan error, 1)
	events := []string{
		toolEvent("call-read", "list_schedules", `{}`),
		toolEvent("call-stale", "manage_check", fmt.Sprintf(`{"id":"%s","revision":%d,"action":"resolve","reason":"旅行者说行李已经拿了"}`, errand.ID, read)),
		toolEvent("call-read-again", "list_schedules", `{}`),
		toolEvent("call-retry", "manage_check", fmt.Sprintf(`{"id":"%s","revision":%d,"action":"resolve","reason":"旅行者说行李已经拿了"}`, errand.ID, read+1)),
		completeEvent(`{"outcome":"quiet"}`),
	}
	ts := httptest.NewServer(http.HandlerFunc(func(res http.ResponseWriter, req *http.Request) {
		switch req.URL.Path {
		case "/v1/companion/run":
			flusher, _ := res.(http.Flusher)
			for _, event := range events {
				io.WriteString(res, event+"\n")
				if flusher != nil {
					flusher.Flush()
				}
			}
		case "/v1/companion/receipt":
			var body struct {
				ID string `json:"id"`
			}
			_ = json.NewDecoder(req.Body).Decode(&body)
			if body.ID == "call-read" {
				// The traveler edits the errand in the app between the
				// model's read and its decision.
				if _, err := s.saveCheck(req.Context(), f.owner, edited); err != nil {
					select {
					case editErr <- err:
					default:
					}
				}
			}
			res.WriteHeader(http.StatusOK)
		default:
			res.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(ts.Close)
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

	f.clock = *runner.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != running.ID {
		t.Fatalf("claim %v %s", err, c.Item.ID)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-editErr:
		t.Fatalf("the traveler's edit failed: %v", err)
	default:
	}

	stored, err := s.readCheck(ctx, f.owner, errand.ID)
	if err != nil {
		t.Fatal(err)
	}
	if stored.Resolved == nil || stored.Enabled || !strings.Contains(stored.Resolution, "行李") {
		t.Fatalf("the retry did not retire the errand: %+v", stored)
	}
	// One traveler edit and one accepted change: the refused attempt wrote
	// nothing of its own.
	if stored.Revision != read+2 {
		t.Fatalf("the stale attempt reached the store: revision %d, want %d", stored.Revision, read+2)
	}
	entries := checkTraceEntries(t, f, c.Lease)
	if !hasCheckTrace(entries, "manage_check", "error", "stale") {
		t.Fatalf("the refused attempt is not in the trace: %+v", entries)
	}
	if !hasCheckTrace(entries, "manage_check", "ok", checkActionResolve) {
		t.Fatalf("the accepted retry is not in the trace: %+v", entries)
	}
}

// A task that changed under the running wake-up ends the attempts instead of
// inviting a retry that can never succeed.
func TestCheckChangedUnderTheWakeUpIsNotRetried(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Goal = "提醒我取行李并赶船"
	r.Mode = "daily"
	r.Clock = "17:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	run := &checkRunContext{currentID: r.ID, conversation: r.Conversation, revision: v.Revision}
	env := &toolEnv{s: s, ident: Identity{ID: f.owner}, forModel: true, check: run}
	call := func(revision int64) ToolResult {
		t.Helper()
		out, err := checkManageTool.run(ctx, env, json.RawMessage(fmt.Sprintf(`{"id":"%s","revision":%d,"action":"update_goal","goal":"只在需要动身去码头时提醒","reason":"旅行者改了计划"}`, r.ID, revision)))
		if err != nil {
			t.Fatal(err)
		}
		return out
	}

	// The traveler edits the very task this wake-up was claimed for.
	edited := v.checkRule
	edited.Goal = "改成 17:30 提醒我出门"
	var after checkState
	f.check("PUT", "", edited, 200, &after)

	if out := call(after.Revision); out.Error != "changed" {
		t.Fatalf("the wake-up kept trying on a task that changed: %+v", out)
	}
	if out := call(v.Revision); out.Error != "changed" {
		t.Fatalf("an older version was not told the task changed: %+v", out)
	}
	if len(run.staged) != 0 {
		t.Fatalf("staged an edit on a task that changed: %+v", run.staged)
	}

	// Without a change, a version the model could not have read is stale, and
	// the version it reads is staged.
	fresh := &checkRunContext{currentID: r.ID, conversation: r.Conversation, revision: after.Revision}
	env.check = fresh
	if out := call(after.Revision + 5); out.Error != "stale" {
		t.Fatalf("an unreadable version was not stale: %+v", out)
	}
	if out := call(after.Revision); out.Status != "ok" || len(fresh.staged) != 1 {
		t.Fatalf("the version it read was not staged: %+v %+v", out, fresh.staged)
	}
}

// A malformed call costs one round, never the whole wake-up.
func TestCheckManageCheckInvalidArgumentsAreCorrectable(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Mode = "daily"
	r.Clock = "17:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)
	run := &checkRunContext{currentID: r.ID, conversation: r.Conversation, revision: v.Revision}
	env := &toolEnv{s: s, ident: Identity{ID: f.owner}, forModel: true, check: run}
	for _, raw := range []string{
		fmt.Sprintf(`{"id":"%s","action":"resolve","reason":"已经拿了"}`, r.ID),
		fmt.Sprintf(`{"id":"%s","action":"resolve","revision":%d,"untrusted":true}`, r.ID, v.Revision),
	} {
		out, err := checkManageTool.run(ctx, env, json.RawMessage(raw))
		if err != nil {
			t.Fatalf("a malformed call ended the wake-up: %v (%s)", err, raw)
		}
		if out.Error != "invalid_arguments" || len(run.staged) != 0 {
			t.Fatalf("a malformed call was not correctable: %+v (%s)", out, raw)
		}
	}
	stored, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil || stored.Resolved != nil || stored.Revision != v.Revision {
		t.Fatalf("a malformed call changed the task: %+v %v", stored, err)
	}
}

func TestReclaimedWakeCannotChangeSibling(t *testing.T) {
	f, r := newCheckFixture(t)
	ctx := context.Background()
	s := f.h.srv
	var first, other checkState
	f.check("PUT", "", r, 200, &first)
	r.ID = checkSiblingID
	r.Mode = "daily"
	r.At = nil
	r.Clock = "19:00"
	f.check("PUT", "", r, 200, &other)
	f.clock = *first.Next
	claim, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	run := &checkRunContext{currentID: first.ID, conversation: first.Conversation, lease: claim.Lease, revision: first.Revision}
	f.clock = f.clock.Add(4 * time.Minute)
	if _, err = s.claimCheck(ctx); err != nil {
		t.Fatal(err)
	}
	args := json.RawMessage(fmt.Sprintf(`{"id":"%s","action":"resolve","revision":%d}`, other.ID, other.Revision))
	result, err := checkManageTool.run(ctx, &toolEnv{s: s, ident: Identity{ID: f.owner}, check: run}, args)
	if err != nil || result.Error != "changed" {
		t.Fatalf("late edit: %+v %v", result, err)
	}
	stored, err := s.readCheck(ctx, f.owner, other.ID)
	if err != nil || !stored.Enabled || stored.Revision != other.Revision {
		t.Fatalf("sibling changed: %+v %v", stored, err)
	}
}
