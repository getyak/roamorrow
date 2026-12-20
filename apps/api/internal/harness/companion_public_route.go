package harness

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"
)

var countryCode = regexp.MustCompile("^[A-Z]{2}$")

// Only current-message public stop labels and a public city cross this boundary.
// Never resolve a place ID, default an origin, or serialize a device context.
var toolPublicRoute = &toolDef{
	name:        "plan_public_route",
	description: "Compute walking or driving legs via Google Maps for public landmarks outside mainland China. Copy the city and ordered stops exactly from this message. Give the country as ISO 3166-1 alpha-2. Never use personal addresses, GPS, saved routes or visit history. Include the returned Google Maps source link and any warning in your answer.",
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
	run: runPublicRoute,
}

type publicRouteArgs struct {
	City    string
	Country string
	Mode    string
	Stops   []string
}

type googleDirections struct {
	Routes []struct {
		Legs []struct {
			Distance *int   `json:"distanceMeters"`
			Duration string `json:"duration"`
		} `json:"legs"`
		Warnings []string `json:"warnings"`
	} `json:"routes"`
}

func (s *Server) routesEnabledFor(owner string) bool {
	if s.cfg.PrivateServer && !footprintUUID.MatchString(s.cfg.GoogleRoutesAccount) {
		return false
	}
	return s.cfg.GoogleRoutesAPIKey != "" && s.socialClient != nil && (s.cfg.GoogleRoutesAccount == "" || s.cfg.GoogleRoutesAccount == owner)
}

func runPublicRoute(ctx context.Context, e *toolEnv, args json.RawMessage) (ToolResult, error) {
	var in publicRouteArgs
	if e.companion == nil || e.companion.PrivateEvidence || !e.s.routesEnabledFor(e.ident.ID) {
		return toolErr("tool_unavailable"), nil
	}
	if decodeToolArgs(args, &in) != nil || !countryCode.MatchString(in.Country) || in.Country == "CN" ||
		(in.Mode != "walk" && in.Mode != "drive") || len(in.Stops) < 2 || len(in.Stops) > 27 || !e.publicDestination(in.City) {
		return toolErr("invalid_arguments"), nil
	}
	points := make([]map[string]string, len(in.Stops))
	addresses := make([]string, len(in.Stops))
	for i, stop := range in.Stops {
		if !e.publicDestination(stop) || !strings.Contains(strings.ToLower(e.currentRequest), strings.ToLower(stop)) || (i > 0 && strings.EqualFold(stop, in.Stops[i-1])) {
			return toolErr("use_original_public_stop_labels"), nil
		}
		addresses[i] = stop + ", " + in.City + ", " + in.Country
		points[i] = map[string]string{"address": addresses[i]}
	}
	last := len(points) - 1
	body, _ := json.Marshal(map[string]any{"origin": points[0], "destination": points[last], "intermediates": points[1:last], "travelMode": strings.ToUpper(in.Mode), "languageCode": "en-US", "regionCode": in.Country})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://routes.googleapis.com/directions/v2:computeRoutes", bytes.NewReader(body))
	if err != nil {
		return toolErr("route_unavailable"), nil
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Goog-Api-Key", e.s.cfg.GoogleRoutesAPIKey)
	req.Header.Set("X-Goog-FieldMask", "routes.legs.distanceMeters,routes.legs.duration,routes.warnings")
	res, err := e.s.socialClient.Do(req)
	if err != nil {
		return toolErr("route_unavailable"), nil
	}
	defer res.Body.Close()
	var output googleDirections
	if res.StatusCode != http.StatusOK || json.NewDecoder(io.LimitReader(res.Body, 1<<20)).Decode(&output) != nil || len(output.Routes) == 0 || len(output.Routes[0].Legs) != last {
		return toolErr("route_unavailable"), nil
	}
	route := output.Routes[0]
	legs := make([]map[string]any, last)
	totalM, totalS := 0, 0.0
	for i, leg := range route.Legs {
		duration, err := time.ParseDuration(leg.Duration)
		if err != nil || duration <= 0 || leg.Distance == nil || *leg.Distance <= 0 || *leg.Distance > 2147483647 {
			return toolErr("route_unavailable"), nil
		}
		legs[i] = map[string]any{"from": in.Stops[i], "to": in.Stops[i+1], "distance_m": *leg.Distance, "duration_s": duration.Seconds()}
		totalM += *leg.Distance
		totalS += duration.Seconds()
	}
	q := url.Values{"api": {"1"}, "origin": {addresses[0]}, "destination": {addresses[last]}, "travelmode": {map[string]string{"walk": "walking", "drive": "driving"}[in.Mode]}}
	if last > 1 {
		q.Set("waypoints", strings.Join(addresses[1:last], "|"))
	}
	link := "https://www.google.com/maps/dir/?" + q.Encode()
	if in.Mode == "walk" {
		route.Warnings = append(route.Warnings, "Walking directions are in beta and may lack sidewalks or pedestrian paths.")
	}
	return toolOK(map[string]any{"provider": "Google Maps", "mode": in.Mode, "legs": legs, "distance_m": totalM, "duration_s": totalS, "warnings": route.Warnings, "url": link}, link), nil
}
