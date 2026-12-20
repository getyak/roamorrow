package harness

import (
	"context"
	"encoding/json"
	"strings"
	"time"
)

// A scheduled check may verify how long a trip takes right now instead of
// guessing a duration. Only public labels the traveler wrote themselves —
// this check's goal and their own messages since the last wake-up — may cross
// the boundary. Observations, device suggestions, calendar entries, saved
// routes and the companion's own earlier wording are never a source of
// labels, and coordinates are never accepted.
var checkTravelTimeTool = &toolDef{
	name:        "check_travel_time",
	description: "Verify how long a trip between public landmarks takes right now. Copy the city and the ordered stops exactly from this check's goal or from the traveler's own recent messages; never use personal addresses, GPS, saved routes, visit history, calendar entries or device suggestions. Give the country as ISO 3166-1 alpha-2. The result is a provider estimate retrieved at retrievedAt, not a guarantee: say when it was retrieved, and include the source link when you write a message.",
	inputSchema: map[string]any{
		"type": "object", "additionalProperties": false,
		"required": []string{"city", "country", "stops", "mode"},
		"properties": map[string]any{
			"city":    map[string]any{"type": "string", "maxLength": 48},
			"country": map[string]any{"type": "string", "pattern": "^[A-Z]{2}$"},
			"mode":    map[string]any{"type": "string", "enum": []string{"walk", "drive"}},
			"stops":   map[string]any{"type": "array", "minItems": 2, "maxItems": 27, "items": map[string]any{"type": "string", "maxLength": 48}},
		},
	},
	run: runCheckTravelTime,
}

func runCheckTravelTime(ctx context.Context, e *toolEnv, args json.RawMessage) (ToolResult, error) {
	var in publicRouteArgs
	if e.check == nil || strings.TrimSpace(e.checkLabels) == "" || !e.s.routesEnabledFor(e.ident.ID) {
		return toolErr("tool_unavailable"), nil
	}
	labels := strings.ToLower(e.checkLabels)
	if decodeToolArgs(args, &in) != nil || !validPublicRouteArgs(in.City, in.Country, in.Mode, in.Stops) ||
		!socialArea.MatchString(in.City) || !strings.Contains(labels, strings.ToLower(in.City)) {
		return toolErr("invalid_arguments"), nil
	}
	for i, stop := range in.Stops {
		if !socialArea.MatchString(stop) || len([]rune(strings.TrimSpace(stop))) < 2 ||
			!strings.Contains(labels, strings.ToLower(stop)) || (i > 0 && strings.EqualFold(stop, in.Stops[i-1])) {
			return toolErr("use_original_public_stop_labels"), nil
		}
	}
	data, link, ok := e.s.computePublicRoute(ctx, in.City, in.Country, in.Mode, in.Stops)
	if !ok {
		return toolErr("route_unavailable"), nil
	}
	data["retrievedAt"] = e.referenceAt.UTC().Format(time.RFC3339)
	return toolOK(data, link), nil
}
