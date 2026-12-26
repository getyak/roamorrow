package harness

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
)

// runQuietWakeUp plays one quiet wake-up with the given decision JSON and
// returns the tool trace it stored, or nil when it stored none.
func runQuietWakeUp(t *testing.T, f *dailyBriefPostgresFixture, id, decision string) []checkTraceEntry {
	t.Helper()
	s := f.h.srv
	ctx := context.Background()
	ts, _ := newScriptedCheckWorker(t, completeEvent(decision))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)
	stored, err := s.readCheck(ctx, f.owner, id)
	if err != nil || stored.Next == nil {
		t.Fatalf("next occurrence: %v %+v", err, stored)
	}
	f.clock = *stored.Next
	c, err := s.claimCheck(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	var trace []byte
	if err = f.db.QueryRow(`SELECT trace_enc FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, c.Lease).Scan(&trace); err != nil {
		t.Fatal(err)
	}
	if len(trace) == 0 {
		return nil
	}
	plain, err := s.crypto.Open(TokenAAD(f.owner, "check-trace/"+c.Lease), trace)
	if err != nil {
		t.Fatal(err)
	}
	var entries []checkTraceEntry
	if err = json.Unmarshal(plain, &entries); err != nil {
		t.Fatal(err)
	}
	return entries
}

// Every silence leaves a judgment: the reason the model gave for staying
// quiet is kept with the result, and a later wake-up can read it back.
func TestCompanionCheckRecordsWhyItStayedQuiet(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Goal = "在咖啡馆专注时别打扰我"
	r.Mode = "daily"
	r.Clock = "15:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	entries := runQuietWakeUp(t, f, r.ID, `{"outcome":"quiet","reason":"还在咖啡馆专注，没有值得打断的事"}`)
	if !hasCheckTrace(entries, "decision", "quiet", "还在咖啡馆专注，没有值得打断的事") {
		t.Fatalf("the silence left no judgment: %+v", entries)
	}
	var feed checkFeed
	f.check("GET", "?conversation="+r.Conversation, nil, 200, &feed)
	if len(feed.Messages) != 0 {
		t.Fatalf("a quiet check wrote to the conversation: %+v", feed.Messages)
	}

	// A later wake-up in this conversation can read why it stayed quiet.
	run := &checkRunContext{conversation: r.Conversation}
	out, err := checkResultsTool.run(ctx, &toolEnv{s: s, ident: Identity{ID: f.owner}, forModel: true, check: run}, json.RawMessage(`{}`))
	if err != nil || out.Status != "ok" {
		t.Fatalf("read_check_results failed: %v %+v", err, out)
	}
	raw, _ := json.Marshal(out.Data)
	if !strings.Contains(string(raw), "没有值得打断的事") {
		t.Fatalf("the earlier reason is not readable: %s", raw)
	}
}

// The recorded reason is bounded by characters, a short multi-byte reason is
// kept whole, and a decision that gave none is not given one.
func TestCompanionCheckKeepsTheReasonBoundedAndNeverInventsOne(t *testing.T) {
	f, r := newCheckFixture(t)
	r.Goal = "在咖啡馆专注时别打扰我"
	r.Mode = "daily"
	r.Clock = "15:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	// 100 characters, 300 bytes: a byte-length bound would slice past the
	// end of the character slice.
	whole := strings.Repeat("理", 100)
	entries := runQuietWakeUp(t, f, r.ID, fmt.Sprintf(`{"outcome":"quiet","reason":"%s"}`, whole))
	found := false
	for _, entry := range entries {
		if entry.Name == "decision" {
			found = true
			if entry.Detail != whole {
				t.Fatalf("a short reason was not kept whole: %d characters", len([]rune(entry.Detail)))
			}
		}
	}
	if !found {
		t.Fatalf("no decision recorded: %+v", entries)
	}

	long := strings.Repeat("由", 400)
	entries = runQuietWakeUp(t, f, r.ID, fmt.Sprintf(`{"outcome":"quiet","reason":"%s"}`, long))
	found = false
	for _, entry := range entries {
		if entry.Name == "decision" {
			found = true
			if len([]rune(entry.Detail)) != 160 {
				t.Fatalf("the recorded reason is not bounded: %d characters", len([]rune(entry.Detail)))
			}
		}
	}
	if !found {
		t.Fatalf("no decision recorded: %+v", entries)
	}

	// The next occurrence gives no reason, and none is invented for it.
	if entries = runQuietWakeUp(t, f, r.ID, `{"outcome":"quiet"}`); len(entries) != 0 {
		for _, entry := range entries {
			if entry.Name == "decision" {
				t.Fatalf("a reason was invented for a decision that gave none: %+v", entry)
			}
		}
	}
}
