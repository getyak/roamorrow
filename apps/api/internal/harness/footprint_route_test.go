package harness

import (
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
)

func TestFootprintRouteBreaksAnImplausibleJump(t *testing.T) {
	start := time.Date(2024, 4, 20, 0, 0, 0, 0, time.UTC)
	points := []footprintTimelinePoint{
		{at: start, segment: "walk", position: [2]float64{121.47, 31.23}},
		{at: start.Add(15 * time.Second), segment: "walk", position: [2]float64{121.4702, 31.2302}},
		{at: start.Add(16 * time.Second), segment: "walk", position: [2]float64{121.67, 31.33}},
	}
	features, gaps := footprintRoute(points, nil)
	if len(features) != 2 || features[0].Geometry["type"] != "LineString" || features[1].Geometry["type"] != "Point" {
		t.Fatalf("expected a walk and an isolated observation, got %v", features)
	}
	if len(gaps) != 1 || gaps[0].Reason != "implausible_speed" || gaps[0].Seconds != 1 {
		t.Fatalf("expected the rejected link to be visible to the client, got %v", gaps)
	}
	paged, boundaryGaps := footprintRoute(points[2:], &points[1])
	if len(paged) != 1 || len(boundaryGaps) != 1 || boundaryGaps[0] != gaps[0] {
		t.Fatalf("a page boundary must report the same gap, got %v", boundaryGaps)
	}
}

func TestFootprintOAuthDocumentKeepsSameOriginFormRequests(t *testing.T) {
	router := gin.New()
	router.GET("/oauth/footprints/authorize", func(c *gin.Context) {
		c.Header("Referrer-Policy", "no-referrer")
		renderFootprintBrowser(c, http.StatusOK, newFootprintBrowserView(c, "attempt", "", "email"))
	})
	response := httptest.NewRecorder()
	router.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "/oauth/footprints/authorize", nil))
	if got := response.Header().Get("Referrer-Policy"); got != "same-origin" {
		t.Fatalf("browser POSTs must preserve their same-origin header without forwarding a referrer across origins, got %q", got)
	}
}

func TestFootprintObservationGapAcrossPages(t *testing.T) {
	a := footprintTimelinePoint{at: time.Unix(1000, 0), segment: "a", position: [2]float64{121, 31}}
	b := a
	b.at = a.at.Add(4 * time.Minute)
	b.position[1] += 0.002
	_, gaps := footprintRoute([]footprintTimelinePoint{b}, &a)
	if len(gaps) != 1 || gaps[0].Reason != "sampling_gap" {
		t.Fatal("a four-minute displaced gap cannot be joined across pages")
	}
	uncertain := 65.0
	a.accuracy, b.accuracy = &uncertain, &uncertain
	if footprintRouteBreak(a, b) != "" {
		t.Fatal("displacement within the accuracy threshold is ambiguous")
	}
	b.at = a.at.Add(11 * time.Minute)
	if footprintRouteBreak(a, b) != "sampling_gap" {
		t.Fatal("retain the ten-minute route break")
	}
}
