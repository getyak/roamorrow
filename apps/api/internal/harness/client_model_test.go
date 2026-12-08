package harness

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/gin-gonic/gin"
)

func TestClientModelRelayPreservesStreamingAndOwnsProviderConfig(t *testing.T) {
	var calls atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		var payload struct {
			Model    string `json:"model"`
			Stream   bool   `json:"stream"`
			Thinking struct {
				Type string `json:"type"`
			} `json:"thinking"`
		}
		if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
			t.Error(err)
		}
		if r.URL.Path != "/chat/completions" || r.Header.Get("Authorization") != "Bearer fixture-provider-key" ||
			payload.Model != ChatModel || payload.Thinking.Type != "disabled" {
			t.Error("relay did not own upstream credentials, route and model")
		}
		if payload.Stream {
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = io.WriteString(w, "data: {\"choices\":[]}\n\ndata: [DONE]\n\n")
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"choices":[]}`)
	}))
	defer upstream.Close()
	s := NewServer(Config{DeepSeekAPIKey: "fixture-provider-key", DeepSeekBaseURL: upstream.URL, RatePerMin: 10, MaxConcurrentUser: 1, MaxConcurrentTotal: 1}, nil, nil)
	s.accountAuth = &firstPartyAuth{}
	s.verifier = &fakeVerifier{tokens: map[string]Identity{"test-account-session": {ID: "example-owner"}}}
	router := gin.New()
	s.Register(router)
	request := func(bearer, body string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, "/v1/harness/model/completions", strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		if bearer != "" {
			req.Header.Set("Authorization", "Bearer "+bearer)
		}
		result := httptest.NewRecorder()
		router.ServeHTTP(result, req)
		return result
	}
	jsonBody := `{"model":"untrusted","messages":[{"role":"user","content":"hi"}],"max_tokens":512,"temperature":0.3,"parallel_tool_calls":true}`
	if r := request("", jsonBody); r.Code != 401 || calls.Load() != 0 {
		t.Fatal("anonymous request reached the upstream")
	}
	if r := request("test-account-session", strings.Replace(jsonBody, "512", "8192", 1)); r.Code != 400 || calls.Load() != 0 {
		t.Fatal("unbounded request reached the upstream")
	}
	if r := request("test-account-session", jsonBody); r.Code != 200 || r.Body.String() != `{"choices":[]}` {
		t.Fatal("JSON completion changed")
	}
	sseBody := strings.TrimSuffix(jsonBody, "}") + `,"stream":true}`
	if r := request("test-account-session", sseBody); r.Code != 200 || r.Header().Get("Content-Type") != "text/event-stream" || !strings.Contains(r.Body.String(), "data: [DONE]") {
		t.Fatal("stream completion changed")
	}
}
