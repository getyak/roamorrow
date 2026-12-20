package harness

import (
	"encoding/json"
	"slices"
	"strings"
	"time"
)

// Catalog v2 is a capability handshake, not a grant. No query text or model
// output participates in negotiation. Keep v1 for clients already in the field.
const (
	locationTool = "get_current_location"
	diningTool   = "search_device_dining"
	mapTool      = "get_map_context"
	areaTool     = "resolve_search_area"
	memoryView   = "preview_memory_change"
)

func deviceAction(name, description string, props map[string]any, required ...string) companionDeviceTool {
	if props == nil {
		props = map[string]any{}
	}
	schema := map[string]any{"type": "object", "properties": props, "additionalProperties": false}
	if len(required) > 0 {
		schema["required"] = required
	}
	return companionDeviceTool{name: name, description: description, schema: schema}
}

func locationAction() companionDeviceTool {
	return deviceAction(locationTool, "Get the traveler's actual current position on this device. The device manages permission and can reuse an existing grant. For where am I, my current city, district, address or seeing my location, purpose=display returns an authorized location_label from the device for your answer when available. For nearby places use nearby to bind the search center. For directions from here use route to bind the device origin. Never infer position from map, history or search results. Respect refusal, named places and quoted content.",
		map[string]any{"purpose": map[string]any{"type": "string", "enum": []string{"display", "nearby", "route"}}}, "purpose")
}

func diningAction() companionDeviceTool {
	return deviceAction(diningTool, "Find food and drinks with Apple Maps around the device after get_current_location purpose nearby succeeds. Independent of server venue coverage. Returns public names, IDs usable with plan_route, straight-line distances and a next_offset when more results exist.", map[string]any{
		"radius_meters": map[string]any{"type": "integer", "minimum": 100, "maximum": 5000, "description": "Defaults to 1500."},
		"offset":        map[string]any{"type": "integer", "minimum": 0, "description": "Use a previous next_offset to see more."},
	})
}

func memoryPresentation() companionDeviceTool {
	d := deviceAction(memoryView, "Propose a permanent dining budget in CNY per person, forgetting that budget, or forgetting a home address only on user request. The device asks for confirmation. This does not change memory yet.", map[string]any{
		"action": map[string]any{"type": "string", "enum": []string{"set_dining_budget", "forget_dining_budget", "forget_home_address"}},
		"amount": map[string]any{"type": "integer", "minimum": 1, "maximum": 100000}}, "action")
	d.presentation = true
	return d
}

func (c *companionTurnContext) negotiateDeviceTools(header string) bool {
	names := strings.Split(header, ",")
	if len(names) > len(companionDeviceTools) {
		return false
	}
	declared := make([]string, 0, len(names))
	for _, raw := range names {
		name := strings.TrimSpace(raw)
		if _, ok := companionDeviceTools[name]; !ok || name == locationView || slices.Contains(declared, name) {
			return false
		}
		declared = append(declared, name)
	}
	c.DeviceTools = declared
	c.CatalogVersion = 2
	// Under v2 a GPS fix can only arrive as a receipt for an outstanding call.
	c.Location = nil
	c.UsesCurrentLocation = false
	c.OriginExpiresAt = nil
	return true
}

type deviceOriginReceipt struct {
	LocationLabel *string    `json:"location_label,omitempty"`
	Manual        bool       `json:"manual,omitempty"`
	Status        string     `json:"status"`
	Name          string     `json:"name,omitempty"`
	Latitude      *float64   `json:"latitude,omitempty"`
	Longitude     *float64   `json:"longitude,omitempty"`
	Approximate   bool       `json:"approximate,omitempty"`
	Accuracy      float64    `json:"accuracy,omitempty"`
	ExpiresAt     *time.Time `json:"expires_at,omitempty"`
}

// Raw origin data is only for the host's encrypted tool context. Build the
// transcript from a whitelist, even for declined, invalid and replayed calls.
func (state *companionCheckpoint) projectDeviceReceipt(name string, raw json.RawMessage, now time.Time) json.RawMessage {
	if name != locationTool && name != mapTool && name != areaTool {
		return raw
	}
	invalid := json.RawMessage(`{"status":"error","error":"invalid_origin_receipt"}`)
	var r deviceOriginReceipt
	if json.Unmarshal(raw, &r) != nil {
		return invalid
	}
	model := map[string]any{"status": r.Status}
	switch r.Status {
	case "unavailable", "denied", "error":
	case "ok":
		var args struct {
			Purpose string `json:"purpose"`
		}
		if state.Pending == nil || state.Pending.Name != name || json.Unmarshal(state.Pending.Arguments, &args) != nil {
			return invalid
		}
		switch {
		case name == locationTool && !r.Manual && args.Purpose == "display":
			// This is an answer, not a search origin. Never pass through raw
			// coordinates, arbitrary place fields or a manually selected area.
			model["display"] = "position_found"
			model["approximate"] = r.Approximate
			if r.LocationLabel != nil {
				label := strings.TrimSpace(*r.LocationLabel)
				if label == "" || len([]rune(label)) > 256 || strings.ContainsAny(label, "\r\n\x00") {
					return invalid
				}
				model["location_label"] = label
			}
		case name == locationTool && !r.Manual && args.Purpose == "route":
			model["origin_source"] = "device_route_ready"
		default:
			if r.Latitude == nil || r.Longitude == nil || !validCompanionCoordinate(*r.Latitude, *r.Longitude) {
				return invalid
			}
			c := &state.Context
			if name == locationTool && !r.Manual {
				if args.Purpose != "nearby" || r.ExpiresAt == nil || !r.ExpiresAt.After(now) || r.Accuracy < 0 {
					return invalid
				}
				c.UsesCurrentLocation = true
				c.Location = &companionFix{Latitude: *r.Latitude, Longitude: *r.Longitude, Approximate: r.Approximate, Accuracy: r.Accuracy}
				c.OriginExpiresAt = r.ExpiresAt
				model["origin_source"] = "authorized_location"
				model["approximate"] = r.Approximate
			} else {
				label := strings.TrimSpace(r.Name)
				if label == "" || len([]rune(label)) > 256 {
					return invalid
				}
				c.UsesCurrentLocation = false
				c.Location = nil
				c.OriginExpiresAt = nil
				c.SearchArea = &companionArea{Name: label, Latitude: *r.Latitude, Longitude: *r.Longitude}
				model["origin_source"] = "selected_area"
				model["area"] = label
			}
		}
	default:
		return invalid
	}
	data, _ := json.Marshal(model)
	return data
}

func mapListAction(name, description string) companionDeviceTool {
	return deviceAction(name, description, map[string]any{
		"offset":   map[string]any{"type": "integer", "minimum": 0},
		"category": map[string]any{"type": "string", "enum": []string{"culture", "nature", "food", "coffee", "work", "wellness", "nightlife", "hidden"}},
	})
}

func mapFilterAction() companionDeviceTool {
	bounds := func(low, high int) map[string]any {
		return map[string]any{"type": "number", "minimum": low, "maximum": high}
	}
	return deviceAction("filter_visible", "Apply or clear filters on the existing map results when requested. Empty filters clear quality filters. No GPS or remote search.", map[string]any{
		"category":       map[string]any{"type": "string", "enum": []string{"culture", "nature", "food", "coffee", "work", "wellness", "nightlife", "hidden"}},
		"solo_score_min": bounds(0, 10), "rating_min": bounds(0, 10), "ambiance_min": bounds(0, 10),
		"quietness": map[string]any{"type": "boolean"}, "solo_friendly": map[string]any{"type": "boolean"},
		"price_max": bounds(1, 4),
	})
}

func scopedRecallAction() companionDeviceTool {
	return deviceAction("recall_memory", "Search this user's past Roamorrow dialogue or own place notes. Specify a source and relevant literal phrase, optionally an inclusive local date range. The traveler reviews the scope on device. Use next_offset to continue the same query. Do not read records for ordinary chat or substitute this for GPS history.", map[string]any{
		"source": map[string]any{"type": "string", "enum": []string{"dialogue", "traveler_note"}},
		"topic":  map[string]any{"type": "string", "minLength": 1, "maxLength": 160},
		"from":   map[string]any{"type": "string", "description": "Inclusive YYYY-MM-DD, with to."},
		"to":     map[string]any{"type": "string", "description": "Inclusive YYYY-MM-DD, with from."},
		"offset": map[string]any{"type": "integer", "minimum": 0},
	}, "source", "topic")
}

// Refresh only a position the device already supplied for this request.
// There is no location inference from the message, a map center or history.
func (state *companionCheckpoint) canRefreshOrigin() bool {
	return state.Context.CatalogVersion >= 2 && !state.Context.PrivateEvidence &&
		slices.Contains(companionOfferedDeviceTools(state.Context), locationTool)
}

func (state *companionCheckpoint) routeNeedsFix(args json.RawMessage, now time.Time) bool {
	if !state.RouteBound || !state.canRefreshOrigin() {
		return false
	}
	var input struct{ Origin string }
	if json.Unmarshal(args, &input) != nil || strings.TrimSpace(input.Origin) != "" {
		return false
	}
	// A route-only receipt is opaque: ask the device to revalidate its local
	// origin immediately before planning, without uploading any coordinates.
	return state.Context.OriginExpiresAt == nil || !state.Context.OriginExpiresAt.After(now)
}

func (state *companionCheckpoint) refreshOriginFor(call ToolCallReq) (*companionPendingTool, error) {
	id, err := newCompanionRecordID()
	if err != nil {
		return nil, err
	}
	args := json.RawMessage(`{"purpose":"nearby"}`)
	if call.Function.Name == "plan_route" {
		args = json.RawMessage(`{"purpose":"route"}`)
	}
	state.AfterFix = &call
	state.ToolCalls++
	state.Trace = append(state.Trace, companionTrace{Name: locationTool, Status: "waiting"})
	return &companionPendingTool{CallID: id, Name: locationTool, Arguments: args}, nil
}

// Caller has locked the run and matched the outstanding call ID and name.
// A host refresh is an internal prerequisite, not a new assistant message.
func (state *companionCheckpoint) acceptDeviceReceipt(raw json.RawMessage, now time.Time) {
	p := state.Pending
	result := state.projectDeviceReceipt(p.Name, raw, now)
	state.recordDeviceReceipt(p.Name, result)
	state.DeviceResumes++
	state.Pending = nil
	var r struct {
		Status string `json:"status"`
		Source string `json:"origin_source"`
	}
	if p.Name == locationTool || p.Name == mapTool || p.Name == areaTool {
		_ = json.Unmarshal(result, &r)
		switch r.Source {
		case "device_route_ready", "authorized_location":
			state.RouteBound = true
		case "selected_area":
			state.RouteBound = false
		}
		if p.Name == locationTool && r.Status != "ok" {
			state.RouteBound = false
			state.Context.UsesCurrentLocation = false
			state.Context.Location = nil
			state.Context.OriginExpiresAt = nil
		}
	}
	if op := state.AfterFix; op != nil {
		if r.Status == "ok" && ((op.Function.Name == "search_places" && (r.Source == "authorized_location" || r.Source == "selected_area")) ||
			(op.Function.Name == "plan_route" && r.Source == "device_route_ready")) {
			return
		}
		state.AfterFix = nil
		code := "location_unavailable"
		if r.Status == "denied" {
			code = "location_denied"
			state.Context.DeviceTools = slices.DeleteFunc(state.Context.DeviceTools, func(n string) bool { return n == locationTool })
		}
		state.Trace = append(state.Trace, companionTrace{Name: op.Function.Name, Status: "error"})
		state.Transcript = append(state.Transcript, companionToolMessage(op.ID, toolErr(code)))
		return
	}
	state.Transcript = append(state.Transcript, ChatMsg{Role: "tool", ToolCallID: p.CallID, Content: boundCompanionToolContent(result)})
}
