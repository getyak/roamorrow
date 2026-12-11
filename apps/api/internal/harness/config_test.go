package harness

import (
	"strings"
	"testing"
)

// TestInvalidModelServiceTokenDoesNotStopTheServer: one unusable capability
// must never stop the whole server. The credential is dropped and the rest of
// the configuration keeps working.
func TestInvalidModelServiceTokenDoesNotStopTheServer(t *testing.T) {
	t.Setenv("HARNESS_MODEL_PROVIDER", "openai_agents")
	t.Setenv("HARNESS_DAILY_BRIEF_WORKER_URL", "https://agent-worker.internal")
	t.Setenv("HARNESS_DAILY_BRIEF_WORKER_TOKEN", strings.Repeat("w", 32))
	t.Setenv("HARNESS_MODEL_WEB_TOKEN", strings.Repeat("a", 64))
	t.Setenv("HARNESS_MODEL_BOT_TOKEN", "too-short")

	cfg, err := LoadConfig()
	if err != nil {
		t.Fatalf("an invalid model service credential must not stop the server: %v", err)
	}
	if cfg.ModelServiceTokens["web"] != strings.Repeat("a", 64) {
		t.Fatal("the valid credential must stay configured")
	}
	if _, ok := cfg.ModelServiceTokens["bot"]; ok {
		t.Fatal("the invalid credential must be dropped")
	}
}

// TestModelServiceTokenOfAnotherProviderIsDropped: a credential of a
// provider that is not configured cannot serve anything, so it is dropped
// instead of stopping the server.
func TestModelServiceTokenOfAnotherProviderIsDropped(t *testing.T) {
	t.Setenv("HARNESS_MODEL_PROVIDER", "deepseek")
	t.Setenv("HARNESS_MODEL_CITY_TOKEN", strings.Repeat("c", 64))

	cfg, err := LoadConfig()
	if err != nil {
		t.Fatalf("an unusable model service credential must not stop the server: %v", err)
	}
	if len(cfg.ModelServiceTokens) != 0 {
		t.Fatalf("the credential must be dropped, got %v", cfg.ModelServiceTokens)
	}
}
