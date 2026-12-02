package main

import (
	"encoding/json"
	"net/http"
	"os"
	"regexp"
	"time"

	"github.com/gin-gonic/gin"
)

var (
	marketingVersion = regexp.MustCompile(`^[0-9]{1,9}(\.[0-9]{1,9}){2}$`)
	buildNumber      = regexp.MustCompile(`^[0-9]{1,9}$`)
	osVersion        = regexp.MustCompile(`^[0-9]{1,9}(\.[0-9]{1,9}){0,2}$`)
)

type testFlightRelease struct {
	Version   string `json:"version"`
	Build     string `json:"build"`
	MinimumOS string `json:"minimumOS"`
	ExpiresAt int64  `json:"expiresAt"`
}

func testFlightUpdate(path string, now func() time.Time) gin.HandlerFunc {
	return func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
		if path == "" {
			c.Status(http.StatusNoContent)
			return
		}
		data, err := os.ReadFile(path)
		var release testFlightRelease
		if err != nil || json.Unmarshal(data, &release) != nil || release.ExpiresAt <= now().Unix() ||
			!marketingVersion.MatchString(release.Version) || !buildNumber.MatchString(release.Build) ||
			!osVersion.MatchString(release.MinimumOS) {
			c.Status(http.StatusNoContent)
			return
		}
		c.JSON(http.StatusOK, release)
	}
}
