package harness

import (
	"maps"
	"slices"
)

// Presentation tools schedule a local view. No journal payload, counts, or
// permission state ever enter the transcript, including on run recovery.
const journalView = "present_device_journal"
const checkView = "preview_companion_check"
const briefView = "preview_daily_brief"
const researchView = "open_travel_research"
const calendarView = "preview_calendar_coordination"
const locationView = "request_location_consent"

func simplePresentation(name, description string) companionDeviceTool {
	return companionDeviceTool{presentation: true, name: name, description: description, schema: map[string]any{
		"type": "object", "properties": map[string]any{}, "additionalProperties": false}}
}

// The header version and device inventory are frozen together in the checkpoint.
// Old clients can only execute their original tools.
func (c *companionTurnContext) enablePresentations() {
	for _, name := range slices.Sorted(maps.Keys(companionDeviceTools)) {
		if name == checkView || name == memoryView || !companionDeviceTools[name].presentation || slices.Contains(c.DeviceTools, name) {
			continue
		}
		if name == locationView && (c.UsesCurrentLocation || c.Location != nil || c.PlaceScope != nil) {
			continue
		}
		c.DeviceTools = append(c.DeviceTools, name)
	}
}

// The catalog advertises implementations only. Actual permissions are
// checked for each invocation and never inferred from a client declaration.
func (s *Server) companionCatalog(owner string) map[string][]string {
	groups := map[string][]string{"server": s.companionToolsFor(owner, companionTurnContext{CatalogVersion: 2})}
	for _, name := range slices.Sorted(maps.Keys(companionDeviceTools)) {
		if name == locationView {
			continue
		} // v1 only
		group := "device"
		if companionDeviceTools[name].presentation {
			group = "presentation"
		}
		groups[group] = append(groups[group], name)
	}
	return groups
}

func journalPresentation() companionDeviceTool {
	return companionDeviceTool{presentation: true, name: journalView,
		description: "Show private GPS samples and stops on this device, including questions about whether you can see the user's tracks. Use recent for where they went recently (defaults to the last seven local calendar days), day for one local date. Overview only shows counts for coverage or all history. Only request on explicit user interest in their own history. Set language from the latest user message, even if the UI language differs. Set metric=walking_distance for walking mileage questions. The device displays facts privately, not measured walking distance. Never infer an empty journal or claim you saw its contents.",
		schema: map[string]any{"type": "object", "additionalProperties": false, "required": []string{"view"},
			"properties": map[string]any{
				"language": map[string]any{"type": "string", "enum": []string{"en", "zh-Hans"}},
				"metric":   map[string]any{"type": "string", "enum": []string{"walking_distance"}},
				"view":     map[string]any{"type": "string", "enum": []string{"overview", "day", "recent"}},
				"date":     map[string]any{"type": "string", "description": "Only for day: today, yesterday, or local YYYY-MM-DD."},
				"days":     map[string]any{"type": "integer", "minimum": 1, "maximum": 99, "description": "Only for recent. Defaults to 7 when omitted."},
			}}}
}

func briefPresentation() companionDeviceTool {
	return companionDeviceTool{presentation: true, name: briefView, description: "Preview a requested daily travel brief subscription for user approval. Never claim it was saved. Use local 24-hour time and an optional IANA time zone.",
		schema: map[string]any{"type": "object", "additionalProperties": false, "required": []string{"time"},
			"properties": map[string]any{"time": map[string]any{"type": "string"}, "zone": map[string]any{"type": "string"},
				"include_footprints": map[string]any{"type": "boolean"}, "notify": map[string]any{"type": "boolean"}}}}
}
