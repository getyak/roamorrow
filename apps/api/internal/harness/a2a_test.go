package harness

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
)

func TestPersonalA2AChat(t *testing.T) {
	h := newTestHarness(t)
	h.auth("owner-session", "owner", "owner@example.test")
	h.auth("other-session", "other", "other@example.test")
	h.model.steps = []ChatResponse{
		{Content: "Pack a rain jacket and allow an extra hour."},
		{Content: "Plan a short loop."},
	}
	r := gin.New()
	h.srv.RegisterPersonalA2A(r, t.Context(), "http://127.0.0.1:18080", "owner")
	call := func(method, path, bearer, body string, want int) map[string]any {
		t.Helper()
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+bearer)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("A2A-Version", "1.0")
		w := httptest.NewRecorder()
		r.ServeHTTP(w, req)
		if w.Code != want {
			t.Fatalf("%s %s: status %d, want %d: %s", method, path, w.Code, want, w.Body)
		}
		var value map[string]any
		if w.Body.Len() > 0 {
			if err := json.Unmarshal(w.Body.Bytes(), &value); err != nil {
				t.Fatal(err)
			}
		}
		return value
	}

	card := call("GET", "/.well-known/agent-card.json", "", "", 200)
	if card["name"] != "Roamorrow" {
		t.Fatalf("wrong discovery card: %v", card)
	}
	const grantPath = "/v1/harness/a2a/grant"
	call("POST", grantPath, "other-session", "", 403)
	grant := call("POST", grantPath, "owner-session", "", 201)["token"].(string)
	call("POST", grantPath, "owner-session", "", 409)
	const sendPath = "/a2a/message:send"
	const message = `{"message":{"role":"ROLE_USER","messageId":"first","parts":[{"text":"{\"request\":\"What should I pack?\",\"history\":[\"not part of this request\"]}"}]},"configuration":{"returnImmediately":true}}`
	call("POST", sendPath, "owner-session", message, 401)
	task := call("POST", sendPath, grant, message, 200)["task"].(map[string]any)
	id := task["id"].(string)
	path := "/a2a/tasks/" + id
	call("GET", path, "other-session", "", 401)
	replay := call("POST", sendPath, grant, message, 200)["task"].(map[string]any)
	if replay["id"] != id {
		t.Fatal("a repeated message must reuse its task")
	}
	call("POST", sendPath, grant, strings.Replace(message, "pack?", "wear?", 1), 409)
	deadline := time.Now().Add(2 * time.Second)
	for {
		task = call(http.MethodGet, path, grant, "", 200)
		if task["status"].(map[string]any)["state"] == "TASK_STATE_COMPLETED" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("task did not complete: %v", task)
		}
		time.Sleep(5 * time.Millisecond)
	}
	artifact := task["artifacts"].([]any)[0].(map[string]any)
	if artifact["parts"].([]any)[0].(map[string]any)["text"] != "Pack a rain jacket and allow an extra hour." {
		t.Fatalf("model response was lost: %v", artifact)
	}
	h.model.mu.Lock()
	if h.model.calls != 1 || len(h.model.reqs[0].Tools) != 0 ||
		h.model.reqs[0].Messages[1].Content != "What should I pack?" {
		t.Fatalf("expected one model call limited to the current message: %v", h.model.reqs)
	}
	h.model.mu.Unlock()
	large := `{"metadata":{"test":true},"message":{"role":"ROLE_USER","messageId":"second","metadata":{},"parts":[{"metadata":{},"text":"{\"request\":\"Any short options?\",\"history\":[\"` +
		strings.Repeat("x", 50000) + `\"]}"}]}}`
	blocking := call("POST", sendPath, grant, large, 200)["task"].(map[string]any)
	if blocking["status"].(map[string]any)["state"] != "TASK_STATE_COMPLETED" {
		t.Fatalf("a default request waits for the reply: %v", blocking)
	}
	h.model.mu.Lock()
	if h.model.calls != 2 || h.model.reqs[1].Messages[1].Content != "Any short options?" {
		t.Fatalf("the model should only see the current question: %v", h.model.reqs)
	}
	h.model.mu.Unlock()
	call("POST", path+":cancel", grant, "", 409)
	call("DELETE", grantPath, "owner-session", "", 204)
	call("GET", path, grant, "", 401)
	second := call("POST", grantPath, "owner-session", "", 201)["token"].(string)
	call("GET", path, second, "", 404)
}
