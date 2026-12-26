package harness

import (
	"context"
	"encoding/json"
	"strings"
	"time"
)

// checkPlaceTopics are the only questions a scheduled check may ask the public
// web. The model picks one of them; it never writes the query, so nothing but
// two public labels the traveler wrote themselves and one fixed phrase can
// leave the account.
var checkPlaceTopics = map[string]string{
	"opening_hours": "opening hours",
	"timetable":     "timetable schedule",
	"closure":       "closure notice closed",
	"status":        "latest status news",
}

// A scheduled check may look up what public sources say about a place instead
// of guessing whether it is open. Only public labels the traveler wrote
// themselves — this check's goal and their own messages since the last
// wake-up — may cross the boundary, and only as a city, a place and one fixed
// topic. Observations, device suggestions, calendar entries, saved routes,
// coordinates and the companion's own earlier wording are never a source.
var checkPlaceStatusTool = &toolDef{
	name:        "check_place_status",
	description: "Look up what public sources say about one place the traveler named: opening hours, a timetable, a closure notice or current status. Copy the city and the place exactly from this check's goal or from the traveler's own recent messages; never use personal addresses, GPS, saved routes, visit history, calendar entries or device suggestions. The result is third-party web content retrieved at retrievedAt, not an observation: it may be outdated, may describe another branch or another date, and never proves that the place is open right now. Quote the source link, say when it was retrieved, and say what it cannot establish.",
	inputSchema: map[string]any{
		"type": "object", "additionalProperties": false,
		"required": []string{"city", "place", "topic"},
		"properties": map[string]any{
			"city":  map[string]any{"type": "string", "maxLength": 48},
			"place": map[string]any{"type": "string", "maxLength": 48},
			"topic": map[string]any{"type": "string", "enum": []string{"opening_hours", "timetable", "closure", "status"}},
		},
	},
	run: runCheckPlaceStatus,
}

func runCheckPlaceStatus(ctx context.Context, e *toolEnv, args json.RawMessage) (ToolResult, error) {
	var in struct {
		City  string `json:"city"`
		Place string `json:"place"`
		Topic string `json:"topic"`
	}
	// The tool exists only inside a wake-up, with the traveler's own words,
	// for a server that can actually reach the provider.
	if e.check == nil || strings.TrimSpace(e.checkLabels) == "" || e.s.cfg.TavilyAPIKey == "" || e.s.accountAuth == nil {
		return toolErr("tool_unavailable"), nil
	}
	if decodeToolArgs(args, &in) != nil {
		return toolErr("invalid_arguments"), nil
	}
	phrase, known := checkPlaceTopics[in.Topic]
	if !known {
		return toolErr("invalid_arguments"), nil
	}
	labels := strings.ToLower(e.checkLabels)
	for _, label := range []string{in.City, in.Place} {
		if !validCheckPlaceLabel(label) {
			return toolErr("invalid_arguments"), nil
		}
		if !strings.Contains(labels, strings.ToLower(strings.TrimSpace(label))) {
			return toolErr("use_original_public_labels"), nil
		}
	}
	query := strings.TrimSpace(in.Place) + " " + strings.TrimSpace(in.City) + " " + phrase
	results, err := e.companionWebSearch(ctx, query)
	if err != nil {
		return toolErr("provider_unavailable"), nil
	}
	items := make([]map[string]any, 0, len(results))
	sources := make([]string, 0, len(results))
	for _, result := range results {
		items = append(items, companionWebResult(result))
		sources = append(sources, result.URL)
	}
	return toolOK(map[string]any{
		"query":           query,
		"results":         items,
		"partial":         len(items) >= companionWebResultsLimit,
		"retrievedAt":     e.referenceAt.UTC().Format(time.RFC3339),
		"source":          "public web search",
		"cannotEstablish": "that the place is open right now, a holiday or temporary closure, or which branch or date a page describes",
	}, sources...), nil
}

// validCheckPlaceLabel keeps a label a public name: letters only, so a
// coordinate, a street number or an account identifier can never become part
// of a query.
func validCheckPlaceLabel(label string) bool {
	trimmed := strings.TrimSpace(label)
	return len([]rune(trimmed)) >= 2 && socialArea.MatchString(trimmed)
}
