package harness

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// The helper runs the production database worker in a process that the parent
// can terminate while an outbound model request is outstanding.
func TestChatRunWorkerProcess(t *testing.T) {
	modelURL := os.Getenv("HARNESS_CHAT_RUN_WORKER_HELPER_URL")
	if modelURL == "" {
		t.Skip("worker subprocess only")
	}
	if !strings.HasPrefix(modelURL, "http://127.0.0.1:") {
		t.Fatal("dedicated loopback model endpoint required")
	}
	f := newDailyBriefPostgresFixture(t)
	offset, err := time.ParseDuration(os.Getenv("HARNESS_CHAT_RUN_WORKER_OFFSET"))
	if err != nil {
		t.Fatal(err)
	}
	f.clock = f.clock.Add(offset)
	s := f.h.srv
	s.cfg.DeepSeekBaseURL = modelURL
	s.agentModel = newDeepSeekClient(s.cfg)
	s.initAgentRuns()
	summary := "Initial calendar evidence"
	if offset > 0 {
		summary = "Updated calendar evidence"
	}
	f.h.google.events = []CalendarEvent{{Summary: summary}}
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()
	s.RunAgentChats(ctx)
}

func TestPostgresChatRunRecoversAfterWorkerProcessDeath(t *testing.T) {
	for _, scenario := range []struct {
		name     string
		offset   time.Duration
		evidence string
		calls    int
	}{
		{"fresh_receipts_reused", agentRunLease + time.Second, "Initial calendar evidence", 2},
		{"expired_calendar_refetched", chatProviderEvidenceTTL, "Updated calendar evidence", 3},
		{"calendar_expires_during_attempt", chatProviderEvidenceTTL - 10*time.Second, "Updated calendar evidence", 3},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			f := newDailyBriefPostgresFixture(t)
			f.h.srv.initAgentRuns()
			ctx, cancel := context.WithTimeout(context.Background(), 18*time.Second)
			defer cancel()
			t.Cleanup(func() {
				for _, query := range []string{
					"DELETE FROM harness.agent_chat_runs WHERE owner_id=$1",
					"DELETE FROM harness.google_tokens WHERE user_id=$1",
					"DELETE FROM harness.profiles WHERE user_id=$1",
					"DELETE FROM harness.user_generations WHERE user_id=$1",
				} {
					if _, err := f.db.Exec(query, f.owner); err != nil {
						t.Error("could not remove worker fixture")
					}
				}
			})

			const original = "Review my trip calendar and confirmed profile"
			store, cipher := f.h.srv.store, f.h.srv.crypto
			if err := store.SaveProfile(ctx, Profile{UserID: f.owner, HomeCity: "Lisbon", AIContextConsent: true}); err != nil {
				t.Fatal(err)
			}
			access, err := cipher.SealToken(f.owner, purposeAccess, []byte("fixture-access-token"))
			if err != nil {
				t.Fatal(err)
			}
			refresh, err := cipher.SealToken(f.owner, purposeRefresh, []byte("fixture-refresh-token"))
			if err != nil {
				t.Fatal(err)
			}
			if err := store.ReplaceConnection(ctx, f.owner, 0, StoredTokens{
				AccessEnc: access, RefreshEnc: refresh, TokenType: "Bearer", Scopes: []string{ScopeCalendarReadonly},
				GoogleSubject: "worker-fixture", ExpiresAt: f.clock.Add(time.Hour),
			}); err != nil {
				t.Fatal(err)
			}

			type modelRequest struct {
				Messages []ChatMsg         `json:"messages"`
				Tools    []json.RawMessage `json:"tools"`
			}
			requests := make(chan modelRequest, MaxChatRounds)
			var modelCalls atomic.Int32
			model := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				var input modelRequest
				if json.NewDecoder(r.Body).Decode(&input) != nil {
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				call := modelCalls.Add(1)
				select {
				case requests <- input:
				case <-r.Context().Done():
					return
				}
				reply := ChatMsg{Role: "assistant", Content: "Recovered trip reply."}
				switch call {
				case 1:
					reply.ToolCalls = []ToolCallReq{
						plannedTool("list_calendar_events", "{}"),
						plannedTool("get_traveler_profile", "{}"),
					}
				case 2:
					<-r.Context().Done()
					return
				}
				_ = json.NewEncoder(w).Encode(map[string]any{"choices": []any{map[string]any{"message": reply}}})
			}))
			t.Cleanup(model.Close)

			startWorker := func(offset time.Duration) *exec.Cmd {
				t.Helper()
				cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestChatRunWorkerProcess$")
				cmd.Env = append(os.Environ(), "HARNESS_CHAT_RUN_WORKER_HELPER_URL="+model.URL,
					"HARNESS_CHAT_RUN_WORKER_OFFSET="+offset.String())
				if err := cmd.Start(); err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() {
					if cmd.ProcessState == nil {
						_ = cmd.Process.Kill()
						_ = cmd.Wait()
					}
				})
				return cmd
			}
			nextRequest := func() modelRequest {
				t.Helper()
				select {
				case req := <-requests:
					return req
				case <-ctx.Done():
					t.Fatal("worker did not reach the expected model round")
					return modelRequest{}
				}
			}

			api := httptest.NewServer(f.h.engine)
			defer api.Close()
			runRequest := func(method, path, token string, body []byte, want int) agentRun {
				t.Helper()
				req, err := http.NewRequestWithContext(ctx, method, api.URL+path, bytes.NewReader(body))
				if err != nil {
					t.Fatal(err)
				}
				req.Header.Set("Authorization", "Bearer "+token)
				req.Header.Set("Content-Type", "application/json")
				resp, err := api.Client().Do(req)
				if err != nil {
					t.Fatal(err)
				}
				defer resp.Body.Close()
				var run agentRun
				if resp.StatusCode != want || json.NewDecoder(resp.Body).Decode(&run) != nil {
					t.Fatalf("%s %s returned HTTP %d", method, path, resp.StatusCode)
				}
				return run
			}
			body, err := json.Marshal(map[string]string{"message": original})
			if err != nil {
				t.Fatal(err)
			}
			owner := dailyBriefFixtureToken
			created := runRequest(http.MethodPut, runPath, owner, body, http.StatusOK)
			if created.Status != "queued" {
				t.Fatalf("run was not queued: %+v", created)
			}
			first := startWorker(0)
			plan := nextRequest()
			before := nextRequest()
			if len(plan.Messages) != 2 || plan.Messages[1].Content != original || len(plan.Tools) != 2 ||
				len(before.Messages) != 2 || !strings.Contains(before.Messages[1].Content, "Initial calendar evidence") {
				t.Fatal("first worker did not plan and finish both fixture reads")
			}
			progress := runRequest(http.MethodGet, runPath, owner, nil, http.StatusOK)
			if progress.Status != "running" || progress.Phase != "synthesizing" || progress.ToolCalls != 2 || progress.Result != nil {
				t.Fatalf("missing persisted progress: %+v", progress)
			}
			if err := first.Process.Kill(); err != nil {
				t.Fatal(err)
			}
			if err := first.Wait(); err == nil {
				t.Fatal("first worker exited without interruption")
			}

			startWorker(scenario.offset)
			resumed := nextRequest()
			if len(resumed.Tools) != 0 || len(resumed.Messages) != 2 {
				t.Fatal("replacement worker replanned the original request")
			}
			content := resumed.Messages[1].Content
			if !strings.Contains(content, original) || !strings.Contains(content, "Lisbon") ||
				!strings.Contains(content, scenario.evidence) || !strings.Contains(content, f.clock.Format(time.RFC3339)) ||
				(scenario.calls == 3 && strings.Contains(content, "Initial calendar evidence")) {
				t.Fatal("replacement worker lost the original request or used stale evidence")
			}
			for {
				got := runRequest(http.MethodGet, runPath, owner, nil, http.StatusOK)
				if got.Status == "completed" {
					if got.ID != created.ID || got.Message != original || got.Result == nil ||
						got.Result.Reply != "Recovered trip reply." || got.ToolCalls != scenario.calls ||
						!slices.Contains(got.Result.Sources, "traveler_profile") || !slices.Contains(got.Result.Sources, "google_calendar") ||
						modelCalls.Load() != 3 {
						t.Fatalf("invalid recovered result: %+v", got)
					}
					break
				}
				if got.Status != "running" {
					t.Fatalf("unexpected execution result: %+v", got)
				}
				time.Sleep(20 * time.Millisecond)
			}
			runRequest(http.MethodGet, runPath, dailyBriefOtherToken, nil, http.StatusNotFound)
			wrongConversation := otherConversation + strings.TrimPrefix(runPath, runConversation)
			runRequest(http.MethodGet, wrongConversation, owner, nil, http.StatusNotFound)
		})
	}
}
