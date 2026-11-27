package harness

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/tkrajina/gpxgo/gpx"
)

type footprintClientTransport func(*http.Request) (*http.Response, error)

func (transport footprintClientTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	return transport(req)
}

func assertFootprintWalkReplay(t *testing.T, handler http.Handler, access string, upload func([]footprint)) {
	t.Helper()
	walk, err := gpx.ParseFile("testdata/footprint_walk.gpx")
	if err != nil {
		t.Fatal(err)
	}
	var records []footprint
	for _, track := range walk.Tracks {
		for i, segment := range track.Segments {
			segmentID := fmt.Sprintf("20240421-0000-4000-8000-%012d", i+1)
			for _, point := range segment.Points {
				if point.Timestamp.IsZero() {
					t.Fatal("walk fixture must include capture timestamps")
				}
				latitude, longitude, accuracy := point.Latitude, point.Longitude, 9.0
				records = append(records, footprint{
					ID: fmt.Sprintf("20240421-0001-4000-8000-%012d", len(records)+1), Kind: "point",
					At: point.Timestamp.UnixMilli(), Latitude: &latitude, Longitude: &longitude,
					Accuracy: &accuracy, Segment: segmentID, Version: 1,
				})
			}
		}
	}
	if len(records) != 5 {
		t.Fatalf("expected five GPX samples, got %d", len(records))
	}

	// The backend orders observations by capture time, including a late upload and retry.
	reversed := slices.Clone(records)
	slices.Reverse(reversed)
	upload(reversed[:2])
	upload(reversed[2:])
	upload(reversed)

	server := httptest.NewServer(handler)
	defer server.Close()
	httpClient := server.Client()
	base := httpClient.Transport
	httpClient.Transport = footprintClientTransport(func(req *http.Request) (*http.Response, error) {
		req = req.Clone(req.Context())
		req.Header.Set("Authorization", "Bearer "+access)
		return base.RoundTrip(req)
	})
	client := mcp.NewClient(&mcp.Implementation{Name: "roamorrow-walk-fixture", Version: "1"}, nil)
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	session, err := client.Connect(ctx, &mcp.StreamableClientTransport{
		Endpoint: server.URL + footprintMCPPath, HTTPClient: httpClient, DisableStandaloneSSE: true,
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()
	catalog, err := session.ListTools(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.ContainsFunc(catalog.Tools, func(tool *mcp.Tool) bool { return tool.Name == footprintTimelineToolName }) {
		t.Fatal("MCP client could not discover the detailed timeline")
	}

	type routePage struct {
		Coverage string `json:"coverage"`
		Route    struct {
			Features []struct {
				Geometry struct {
					Type        string      `json:"type"`
					Coordinates [][]float64 `json:"coordinates"`
				} `json:"geometry"`
				Properties struct {
					SampleIDs []string    `json:"sample_ids"`
					SampledAt []time.Time `json:"sampled_at"`
				} `json:"properties"`
			} `json:"features"`
		} `json:"route"`
		Gaps  []footprintRouteGap `json:"route_gaps"`
		Count int                 `json:"track_point_count"`
		Next  string              `json:"route_next_cursor"`
	}
	readPage := func(cursor string) routePage {
		t.Helper()
		result, err := session.CallTool(ctx, &mcp.CallToolParams{Name: footprintTimelineToolName,
			Arguments: map[string]any{"date": "2024-04-21", "time_zone": "Asia/Shanghai", "section": "route", "limit": 3, "cursor": cursor}})
		if err != nil {
			t.Fatal(err)
		}
		if result.IsError {
			t.Fatal("detailed route call failed")
		}
		data, err := json.Marshal(result.StructuredContent)
		if err != nil {
			t.Fatal(err)
		}
		var page routePage
		if err := json.Unmarshal(data, &page); err != nil {
			t.Fatal(err)
		}
		return page
	}
	first := readPage("")
	if first.Next == "" || first.Count != 3 || len(first.Gaps) != 0 {
		t.Fatalf("unexpected first route page: count=%d, gaps=%d, has_next=%t", first.Count, len(first.Gaps), first.Next != "")
	}
	second := readPage(first.Next)
	if second.Next != "" || second.Count != 2 || len(second.Gaps) != 1 || second.Gaps[0].Reason != "sampling_gap" ||
		second.Gaps[0].Seconds != 22*60 || second.Gaps[0].After.UnixMilli() != records[2].At ||
		second.Gaps[0].Before.UnixMilli() != records[3].At {
		t.Fatal("MCP must retain the sampling gap at a page boundary and serve each uploaded sample once")
	}
	index := 0
	for _, page := range []routePage{first, second} {
		if page.Coverage != "partial" || len(page.Route.Features) != 1 {
			t.Fatal("each GPX segment should appear as its own map line with partial day coverage")
		}
		line := page.Route.Features[0]
		if line.Geometry.Type != "LineString" || len(line.Geometry.Coordinates) != page.Count ||
			len(line.Properties.SampleIDs) != page.Count || len(line.Properties.SampledAt) != page.Count {
			t.Fatal("line geometry, sample identities and timestamps must align")
		}
		for i, position := range line.Geometry.Coordinates {
			record := records[index]
			if len(position) != 2 || position[0] != *record.Longitude || position[1] != *record.Latitude ||
				line.Properties.SampleIDs[i] != record.ID || line.Properties.SampledAt[i].UnixMilli() != record.At {
				t.Fatalf("GeoJSON sample %d differed from the uploaded GPX point", index)
			}
			index++
		}
	}
}
