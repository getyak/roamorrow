package harness

import "slices"

// iOS owns both the private observations and the eventual write. There is
// intentionally no approve/commit argument on any model-callable tool.
const (
	tripPace  = "review_travel_pace"
	tripRead  = "read_chat_trip"
	tripDraft = "draft_chat_trip"
	tripEdit  = "edit_chat_trip"
)

var tripTools = []string{tripPace, tripRead, tripDraft, tripEdit}

func tripTool(name string) companionDeviceTool {
	type fields = map[string]any
	obj := func(p fields, required ...string) fields {
		result := fields{"type": "object", "properties": p, "additionalProperties": false}
		if len(required) > 0 {
			result["required"] = required
		}
		return result
	}
	list := func(items fields) fields { return fields{"type": "array", "items": items} }
	str := fields{"type": "string"}
	integer := fields{"type": "integer"}
	stop := func() fields {
		return fields{
			"title": str, "time": str, "minutes": integer, "locked": fields{"type": "boolean"},
			"activity": fields{"type": "string", "enum": []string{"indoor", "outdoor", "transit", "other"}},
			"kind":     fields{"type": "string", "enum": []string{"visit", "food", "stay", "travel", "free"}},
			"note":     str,
		}
	}
	def := companionDeviceTool{name: name}
	switch name {
	case tripPace:
		def.description = "Ask on iPhone which aggregate history to share for this trip: past planned stops per day and/or typical duration of recent everyday stops. No locations. Respect skip; never infer a preference or visit from a plan."
		def.schema = obj(fields{})
	case tripRead:
		def.description = "Read this conversation's latest draft or saved itinerary before corrections. Returns revision and stop IDs. Optional offset for next page."
		def.schema = obj(fields{"offset": integer})
	case tripDraft:
		def.description = "Stage a NEW trip for review, never save. Use local YYYY-MM-DD dates, consecutive days, IANA timezone, HH:mm and minutes. Set kind for every stop, food for dining and stay for hotels. Use public venue names as titles when known. Never invent addresses. Lock only fixed bookings or explicitly pinned stops. Notes are saved; omit private reasoning."
		day := obj(fields{"date": str, "city": str, "timezone": str, "stops": list(obj(stop(), "title", "time", "minutes"))}, "date", "city", "timezone", "stops")
		def.schema = obj(fields{"title": str, "summary": str, "days": list(day)}, "title", "summary", "days")
	case tripEdit:
		def.description = "Stage only the requested changes to the chat trip. Copy revision from read_chat_trip. update/remove require id, add requires date/title/time/minutes. Omit unchanged fields. date moves a stop to an existing day. Locked stops cannot change."
		op := stop()
		op["id"] = str
		op["date"] = str
		op["action"] = fields{"type": "string", "enum": []string{"add", "update", "remove"}}
		def.schema = obj(fields{"revision": str, "summary": str, "changes": list(obj(op, "action"))}, "revision", "summary", "changes")
	}
	return def
}

func tripInstructions(device []string) string {
	if !slices.Contains(device, tripDraft) {
		return ""
	}
	return `When asked to create or save an itinerary in My Trips, actually call draft_chat_trip once details suffice. If a consequential choice like dates is missing ask with useful options. For corrections read_chat_trip then edit_chat_trip, never create a duplicate. Preserve free time and fixed bookings. Repair validation errors with the smallest change. The user approves on the native card. Only after a successful preview say the draft awaits confirmation; never claim saved/changed before a saved readback. Keep the reply short and let the card show the schedule.
Finish any needed public research first. For personal pacing, lessons from earlier plans or daily tracks use review_travel_pace when offered, not journal display. Skip history if declined. Use other history tools only for specifically requested route or place comparisons. Distinguish sparse everyday samples from planned density, explain the effect briefly in the reply, not saved notes. Current instructions always win.
`
}
