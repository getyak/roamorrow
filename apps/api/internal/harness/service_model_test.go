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

// Deployed web, bot and city callers hold their own service credential. They
// may generate text through the same OpenAI worker, but they can never reach
// account or device tools, and an account bearer is not a service credential.
func TestServiceModelUsesSeparateCredentialsAndStaysTextOnly(t *testing.T) {
	const webToken = "web-service-credential-of-64-hex-characters-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	const botToken = "bot-service-credential-of-64-hex-characters-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	var calls atomic.Int32
	worker := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		var input clientModelRequest
		if r.URL.Path != "/v1/model/completions" || r.Header.Get("Authorization") != "Bearer "+webToken ||
			json.NewDecoder(r.Body).Decode(&input) != nil || len(input.Tools) != 0 || input.Stream {
			t.Error("service relay did not preserve the text-only boundary")
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"model":"gpt-6.2-sol","choices":[{"message":{"role":"assistant","content":"Hello"},"finish_reason":"stop"}]}`)
	}))
	defer worker.Close()

	s := NewServer(Config{
		ModelProvider: "openai_agents", DailyBriefWorkerURL: worker.URL, DailyBriefWorkerToken: webToken,
		ModelServiceTokens: map[string]string{"web": webToken, "bot": botToken},
		RatePerMin:         10, MaxConcurrentUser: 1, MaxConcurrentTotal: 1,
	}, nil, nil)
	s.modelRelay.client = worker.Client()
	router := gin.New()
	s.Register(router)

	post := func(service, bearer, body string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(http.MethodPost, "/v1/harness/service-model/"+service+"/chat/completions", strings.NewReader(body))
		r.Header.Set("Content-Type", "application/json")
		if bearer != "" {
			r.Header.Set("Authorization", "Bearer "+bearer)
		}
		w := httptest.NewRecorder()
		router.ServeHTTP(w, r)
		return w
	}

	const textOnly = `{"model":"roamorrow-harness","messages":[{"role":"user","content":"Hi"}],"max_tokens":512}`
	const withTools = `{"model":"roamorrow-harness","messages":[{"role":"user","content":"Hi"}],"max_tokens":512,"tools":[{"type":"function","function":{"name":"search_places","parameters":{"type":"object"}}}]}`
	const streaming = `{"model":"roamorrow-harness","messages":[{"role":"user","content":"Hi"}],"max_tokens":512,"stream":true}`

	for name, w := range map[string]*httptest.ResponseRecorder{
		"anonymous":         post("web", "", textOnly),
		"account bearer":    post("web", "signed-in-account", textOnly),
		"other service":     post("web", botToken, textOnly),
		"unconfigured":      post("city", webToken, textOnly),
		"tool request":      post("web", webToken, withTools),
		"streaming request": post("web", webToken, streaming),
	} {
		if w.Code != http.StatusUnauthorized && w.Code != http.StatusBadRequest {
			t.Fatalf("%s request was not refused: %d %s", name, w.Code, w.Body.String())
		}
	}
	if calls.Load() != 0 {
		t.Fatalf("a refused service request reached the agent worker: %d", calls.Load())
	}

	w := post("web", webToken, textOnly)
	if w.Code != http.StatusOK || calls.Load() != 1 ||
		!strings.Contains(w.Header().Get("Content-Type"), "application/json") ||
		!strings.Contains(w.Body.String(), "Hello") {
		t.Fatalf("the web service could not generate text: %d %s", w.Code, w.Body.String())
	}
	if w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("service model responses must not be cached: %q", w.Header().Get("Cache-Control"))
	}
}
