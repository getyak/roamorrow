package harness

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"
)

const (
	runConversation   = "/v1/harness/chat-runs/544338d4-aa7f-4648-8501-beef733437b5"
	otherConversation = "/v1/harness/chat-runs/5223d28a-66a3-4d3f-8a73-42306f0c9674"
	runPath           = runConversation + "/2002fd9e-599d-4fa3-aa72-4ea124168c9b"
)

func TestChatRunsUnavailableWithoutDurableStore(t *testing.T) {
	h := newTestHarness(t)
	h.auth("run-test", "owner", "owner@example.test")
	resp := doJSON(t, h, http.MethodGet, "/v1/harness/chat-runs/capabilities", "run-test", nil)
	if resp.Code != http.StatusOK || !strings.Contains(resp.Body.String(), `"available":false`) {
		t.Fatalf("capabilities: %d %s", resp.Code, resp.Body.String())
	}
}

func TestPostgresChatRunResumesAndOnlyDeliversToMatchingConversation(t *testing.T) {
	f := newDailyBriefPostgresFixture(t)
	f.h.srv.agentModel = &fakeDeepSeek{steps: []ChatResponse{{Content: "Synthetic result"}}}
	ctx := context.Background()
	query := map[string]string{"message": "My original trip question"}
	f.h.srv.initAgentRuns()
	t.Cleanup(func() {
		if _, err := f.db.Exec(`DELETE FROM harness.agent_chat_runs WHERE owner_id IN ($1,$2)`, f.owner, f.other); err != nil {
			t.Error("cleanup test runs")
		}
		_, _ = f.db.Exec(`DELETE FROM harness.user_generations WHERE user_id IN ($1,$2)`, f.owner, f.other)
	})
	request := func(method, path, token string, body any, code int) map[string]any {
		t.Helper()
		w := doJSON(t, f.h, method, path, token, body)
		var out map[string]any
		if w.Code != code || json.Unmarshal(w.Body.Bytes(), &out) != nil {
			t.Fatalf("%s %s: %d %s", method, path, w.Code, w.Body.String())
		}
		return out
	}
	owner, other := dailyBriefFixtureToken, dailyBriefOtherToken
	if run := request(http.MethodPut, runPath, owner, query, 200); run["status"] != "queued" {
		t.Fatalf("new run: %#v", run)
	}
	request(http.MethodPut, runPath, owner, query, 200)
	request(http.MethodPut, runPath, owner, map[string]string{"message": "changed"}, 409)
	request(http.MethodGet, runPath, other, nil, 404)
	request(http.MethodGet, otherConversation+runPath[len(runConversation):], owner, nil, 404)
	claimed, err := f.h.srv.agentRuns.claim(ctx, f.clock)
	if err != nil || claimed == nil {
		t.Fatalf("claim: %v", err)
	}
	if duplicate, err := f.h.srv.agentRuns.claim(ctx, f.clock); duplicate != nil || err != nil {
		t.Fatalf("a healthy lease should exclude other workers: %#v %v", duplicate, err)
	}
	otherPath := otherConversation + runPath[len(runConversation):]
	request(http.MethodPut, otherPath, other, map[string]string{"message": "Other request"}, 200)
	otherClaim, err := f.h.srv.agentRuns.claim(ctx, f.clock)
	if err != nil || otherClaim == nil || otherClaim.key.owner != f.other {
		t.Fatalf("independent claim: %#v %v", otherClaim, err)
	}
	if err := f.h.srv.agentRuns.finish(ctx, *otherClaim, f.clock, "completed", "", &ChatReply{Reply: "Other result"}); err != nil {
		t.Fatal(err)
	}
	request(http.MethodGet, otherPath, owner, nil, 404)
	if got := request(http.MethodGet, otherPath, other, nil, 200); got["result"].(map[string]any)["reply"] != "Other result" {
		t.Fatalf("reverse completion was delivered to the wrong conversation: %#v", got)
	}

	if err := f.h.srv.agentRuns.save(ctx, *claimed, f.clock, "reading", 1, []byte("checkpoint")); err != nil {
		t.Fatal(err)
	}
	if run := request(http.MethodGet, runPath, owner, nil, 200); run["phase"] != "reading" || run["tool_calls"] != float64(1) {
		t.Fatalf("progress: %#v", run)
	}
	f.clock = f.clock.Add(agentRunLease + time.Second)
	reopened := &agentRunStore{postgres: NewPostgresStore(f.db), cipher: f.h.srv.crypto}
	recovered, err := reopened.claim(ctx, f.clock)
	if err != nil || recovered == nil || string(recovered.checkpoint) != "checkpoint" {
		t.Fatalf("checkpoint recovery: %#v %v", recovered, err)
	}
	reply := ChatReply{Reply: "Synthetic result", ToolCalls: []ChatTrace{}, Sources: []string{}}
	if err := reopened.finish(ctx, *claimed, f.clock, "completed", "", &reply); err == nil {
		t.Fatal("old worker committed using a reclaimed lease")
	}
	if err := reopened.finish(ctx, *recovered, f.clock, "completed", "", &reply); err != nil {
		t.Fatal(err)
	}
	got := request(http.MethodGet, runPath, owner, nil, 200)
	if got["message"] != query["message"] || got["status"] != "completed" || got["result"].(map[string]any)["reply"] != reply.Reply {
		t.Fatalf("deliverable: %#v", got)
	}
	list := request(http.MethodGet, runConversation, owner, nil, 200)
	if len(list["runs"].([]any)) != 1 {
		t.Fatalf("conversation history: %#v", list)
	}
	if _, err := f.h.srv.store.RequestAccountDeletion(ctx, Identity{ID: f.owner, Email: "fixture@example.test"}, f.clock); err != nil {
		t.Fatal(err)
	}
	request(http.MethodGet, runPath, owner, nil, 404)
}

func TestPostgresChatRunCancellationPreventsLateCompletion(t *testing.T) {
	f := newDailyBriefPostgresFixture(t)
	f.h.srv.agentModel = &fakeDeepSeek{steps: []ChatResponse{{Content: "Synthetic result"}}}
	ctx := context.Background()
	f.h.srv.initAgentRuns()
	t.Cleanup(func() {
		_, _ = f.db.Exec(`DELETE FROM harness.agent_chat_runs WHERE owner_id=$1`, f.owner)
		_, _ = f.db.Exec(`DELETE FROM harness.user_generations WHERE user_id=$1`, f.owner)
	})
	to := dailyBriefFixtureToken
	if w := doJSON(t, f.h, http.MethodPut, runPath, to, map[string]string{"message": "Compare options"}); w.Code != http.StatusOK {
		t.Fatalf("create: %d %s", w.Code, w.Body)
	}
	claim, err := f.h.srv.agentRuns.claim(ctx, f.clock)
	if err != nil || claim == nil {
		t.Fatalf("claim: %v", err)
	}
	w := doJSON(t, f.h, http.MethodDelete, runPath, to, nil)
	if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"status":"cancelled"`) {
		t.Fatalf("cancel: %d %s", w.Code, w.Body)
	}
	reply := ChatReply{Reply: "should not be delivered"}
	if err := f.h.srv.agentRuns.finish(ctx, *claim, f.clock, "completed", "", &reply); err == nil {
		t.Fatal("late worker committed a result")
	}
	w = doJSON(t, f.h, http.MethodGet, runPath, to, nil)
	if strings.Contains(w.Body.String(), "should not be delivered") || !strings.Contains(w.Body.String(), `"status":"cancelled"`) {
		t.Fatalf("cancelled status: %d %s", w.Code, w.Body)
	}
}

func TestPostgresChatRunReconnectsOnlyOriginalAccountAndRevokesDelivery(t *testing.T) {
	f := newDailyBriefPostgresFixture(t)
	ctx := context.Background()
	server := f.h.srv
	server.initAgentRuns()
	t.Cleanup(func() {
		for _, table := range []string{"oauth_states", "google_tokens", "profiles", "user_generations"} {
			if _, err := f.db.Exec("DELETE FROM harness."+table+" WHERE user_id=$1", f.owner); err != nil {
				t.Errorf("cleanup %s: %v", table, err)
			}
		}
		_, _ = f.db.Exec(`DELETE FROM harness.agent_chat_runs WHERE owner_id=$1`, f.owner)
	})
	if err := server.store.SaveProfile(ctx, Profile{UserID: f.owner, AIContextConsent: true}); err != nil {
		t.Fatal(err)
	}
	token := dailyBriefFixtureToken
	const oauthStart = "/v1/harness/google/start"
	startAuthorization := func(path string, body any) string {
		t.Helper()
		w := doJSON(t, f.h, http.MethodPost, path, token, body)
		var out struct {
			URL string `json:"authorization_url"`
		}
		if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &out) != nil {
			t.Fatalf("OAuth start: %d %s", w.Code, w.Body)
		}
		parsed, err := url.Parse(out.URL)
		if err != nil || !strings.Contains(parsed.Query().Get("scope"), ScopeCalendarReadonly) {
			t.Fatalf("OAuth scope: %v", out.URL)
		}
		return parsed.Query().Get("state")
	}
	finishAuthorization := func(state, email, subject, expectedStatus string) {
		t.Helper()
		f.h.google.email, f.h.google.subject = email, subject
		w := doJSON(t, f.h, http.MethodGet, "/v1/harness/google/callback?code=good-code&state="+
			url.QueryEscape(state), "", nil)
		if w.Code != http.StatusFound || !strings.HasSuffix(w.Header().Get("Location"), "status="+expectedStatus) {
			t.Fatalf("OAuth callback: %d %s", w.Code, w.Header().Get("Location"))
		}
	}

	const originalEmail, calendarSubject = "calendar-owner@example.test", "original-provider-sub"
	finishAuthorization(startAuthorization(oauthStart, map[string]bool{"calendar": true, "mail": false}),
		originalEmail, calendarSubject, "connected")
	f.h.google.eventsErr = errGoogleUnauthorized
	f.h.model.steps = []ChatResponse{
		{ToolCalls: []ToolCallReq{plannedTool("list_calendar_events", "{}")}},
		{Content: "Reconnect your calendar."},
		{ToolCalls: []ToolCallReq{plannedTool("list_calendar_events", "{}")}},
		{Content: "Verified calendar fixture."},
	}
	if w := doJSON(t, f.h, http.MethodPut, runPath, token, map[string]string{"message": "Check my original trip calendar"}); w.Code != http.StatusOK {
		t.Fatalf("create: %d %s", w.Code, w.Body)
	}
	run, err := server.agentRuns.claim(ctx, f.clock)
	if err != nil || run == nil {
		t.Fatalf("claim: %v", err)
	}
	server.processAgentChat(ctx, *run)
	waiting, err := server.agentRuns.read(ctx, run.key, f.clock)
	if err != nil || waiting.Status != "waiting" || waiting.Failure != "reauthorization_required" || waiting.ToolCalls != 1 {
		t.Fatalf("waiting: %#v %v", waiting, err)
	}
	finishAuthorization(startAuthorization(runPath+"/reconnect", nil), originalEmail, "different-provider-sub", "error")
	previous, err := server.store.GetTokens(ctx, f.owner)
	if err != nil || previous.GoogleEmail != originalEmail {
		t.Fatalf("reconnect changed the connected account: %v", err)
	}
	if denied, err := server.agentRuns.claim(ctx, f.clock); denied != nil || err != nil {
		t.Fatalf("unverified reconnect resumed: %#v %v", denied, err)
	}
	cancelPath := runConversation + "/2002fd9e-599d-4fa3-aa72-4ea124168c9c"
	if w := doJSON(t, f.h, http.MethodPut, cancelPath, token, map[string]string{"message": "Calendar request I will cancel"}); w.Code != http.StatusOK {
		t.Fatalf("create to cancel: %d %s", w.Code, w.Body)
	}
	toCancel, err := server.agentRuns.claim(ctx, f.clock)
	if err != nil || toCancel == nil {
		t.Fatalf("claim to cancel: %v", err)
	}
	if err := server.agentRuns.finish(ctx, *toCancel, f.clock, "waiting", "reauthorization_required", nil); err != nil {
		t.Fatal(err)
	}
	cancelledState := startAuthorization(cancelPath+"/reconnect", nil)
	if w := doJSON(t, f.h, http.MethodDelete, cancelPath, token, nil); w.Code != http.StatusOK {
		t.Fatalf("cancel after OAuth start: %d %s", w.Code, w.Body)
	}
	finishAuthorization(cancelledState, originalEmail, calendarSubject, "error")
	stillConnected, err := server.store.GetTokens(ctx, f.owner)
	if err != nil || stillConnected.Generation != previous.Generation {
		t.Fatalf("cancelled run changed the connection: %v", err)
	}

	finishAuthorization(startAuthorization(runPath+"/reconnect", nil), "renamed-owner@example.test", calendarSubject, "connected")
	f.h.google.eventsErr = nil
	resumed, err := server.agentRuns.claim(ctx, f.clock)
	if err != nil || resumed == nil || resumed.key != run.key || resumed.message != run.message {
		t.Fatalf("resume: %#v %v", resumed, err)
	}
	server.processAgentChat(ctx, *resumed)
	completed, err := server.agentRuns.read(ctx, resumed.key, f.clock)
	if err != nil || completed.Status != "completed" || completed.Result == nil ||
		len(completed.Result.Sources) != 1 || completed.Result.Sources[0] != "google_calendar" {
		t.Fatalf("completed: %#v %v", completed, err)
	}
	changedTokens, err := server.store.GetTokens(ctx, f.owner)
	if err != nil {
		t.Fatal(err)
	}
	changedTokens.ExpiresAt = f.clock
	if err := server.store.CommitTokens(ctx, f.owner, changedTokens.Generation, changedTokens); err != nil {
		t.Fatal(err)
	}
	f.h.google.lastWindowFrom = time.Time{}
	f.h.google.refreshFn = func(old TokenSet) (TokenSet, error) {
		changedTokens.Scopes = []string{}
		if err := server.store.CommitTokens(ctx, f.owner, changedTokens.Generation, changedTokens); err != nil {
			return TokenSet{}, err
		}
		// A second, older refresh returns the prior scopes after the first narrows them.
		old.Expiry = f.clock.Add(time.Hour)
		return old, nil
	}
	result, err := server.ExecuteTool(ctx, Identity{ID: f.owner}, "list_calendar_events", json.RawMessage("{}"), false)
	if err != nil || result.Error != "missing_scope" || !f.h.google.lastWindowFrom.IsZero() {
		t.Fatalf("same-generation narrowing still dispatched a calendar read: %#v %v", result, err)
	}
	revoked, err := server.agentRuns.read(ctx, resumed.key, f.clock)
	if err != nil || revoked.Result != nil || revoked.Failure != "authorization_changed" {
		t.Fatalf("revoked delivery: %#v %v", revoked, err)
	}
}

func TestPostgresChatRunKeepsOldRunVisibleAfterCompletion(t *testing.T) {
	f := newDailyBriefPostgresFixture(t)
	server := f.h.srv
	server.initAgentRuns()
	store := server.agentRuns
	t.Cleanup(func() {
		_, _ = f.db.Exec(`DELETE FROM harness.agent_chat_runs WHERE owner_id=$1`, f.owner)
		_, _ = f.db.Exec(`DELETE FROM harness.user_generations WHERE user_id=$1`, f.owner)
	})
	ctx := context.Background()
	key := agentRunKey{f.owner, strings.TrimPrefix(runConversation, "/v1/harness/chat-runs/"), "2002fd9e-599d-4fa3-aa72-4ea124168c9b"}
	if _, err := store.enqueue(ctx, key, "Waiting for the original question", f.clock); err != nil {
		t.Fatal(err)
	}
	run, err := store.claim(ctx, f.clock)
	if err != nil || run == nil || run.key != key {
		t.Fatalf("first claim: %#v %v", run, err)
	}
	for i := 1; i <= 21; i++ {
		now := f.clock.Add(time.Duration(i) * time.Second)
		other := agentRunKey{f.owner, key.conversation, fmt.Sprintf("10000000-aaaa-bbbb-cccc-%012d", i)}
		if _, err := store.enqueue(ctx, other, "Later request", now); err != nil {
			t.Fatal(err)
		}
		claim, err := store.claim(ctx, now)
		if err != nil || claim == nil || claim.key != other {
			t.Fatalf("later run %d: %#v %v", i, claim, err)
		}
		if err := store.finish(ctx, *claim, now, "completed", "", nil); err != nil {
			t.Fatal(err)
		}
	}
	now := f.clock.Add(time.Minute)
	got, err := store.list(ctx, f.owner, key.conversation, now)
	if err != nil || len(got) != 21 || got[20].ID != key.id || got[20].Status != "running" {
		t.Fatalf("older active run dropped, count=%d, error=%v", len(got), err)
	}
	if err := store.finish(ctx, *run, now, "completed", "", &ChatReply{Reply: "Answer to the original question"}); err != nil {
		t.Fatal(err)
	}
	got, err = store.list(ctx, f.owner, key.conversation, now)
	if err != nil || len(got) != 20 || got[19].ID != key.id || got[19].Result == nil {
		t.Fatalf("older completion dropped before delivery, count=%d, error=%v", len(got), err)
	}
}
