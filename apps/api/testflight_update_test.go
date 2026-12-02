package main

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
)

func TestTestFlightUpdateFeed(t *testing.T) {
	path := filepath.Join(t.TempDir(), "latest.json")
	router := gin.New()
	now := func() time.Time { return time.Unix(100, 0) }
	router.GET("/v1/ios/testflight-update", testFlightUpdate(path, now))

	for _, tc := range []struct {
		name   string
		feed   string
		status int
	}{
		{"missing", "", http.StatusNoContent},
		{"valid", `{"version":"1.0.10","build":"32","minimumOS":"17.0","expiresAt":101}`, http.StatusOK},
		{"expired", `{"version":"1.0.10","build":"32","minimumOS":"17.0","expiresAt":100}`, http.StatusNoContent},
		{"invalid", `{"version":"1.0.10","expiresAt":101}`, http.StatusNoContent},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if tc.feed != "" {
				if err := os.WriteFile(path, []byte(tc.feed), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			response := httptest.NewRecorder()
			router.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "/v1/ios/testflight-update", nil))
			if response.Code != tc.status || response.Header().Get("Cache-Control") != "no-store" {
				t.Fatalf("status=%d header=%v body=%s", response.Code, response.Header(), response.Body)
			}
			if response.Code == http.StatusOK && response.Body.String() != tc.feed {
				t.Fatalf("unexpected response: %s", response.Body)
			}
		})
	}
}
