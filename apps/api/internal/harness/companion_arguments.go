package harness

import (
	"bytes"
	"encoding/json"
	"fmt"
	"maps"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

// Only schema paths and rules may enter the trace. Never echo rejected keys,
// user-provided values, or the decoder's error (which can contain both).
type companionArgumentIssue struct {
	Field string `json:"field"`
	Rule  string `json:"rule"`
	Hint  string `json:"hint"`
}

func issue(field, rule, hint string) *companionArgumentIssue {
	return &companionArgumentIssue{Field: field, Rule: rule, Hint: hint}
}

func (s *companionCheckpoint) rejectArguments(call ToolCallReq, problem *companionArgumentIssue) {
	name := call.Function.Name
	failure := toolErr("invalid_arguments")
	if name == journalView {
		failure.Error = "invalid_journal_arguments"
	}
	failure.Data = map[string]any{"executed": false, "retry_with_corrected_arguments": true, "issue": problem}
	s.Trace = append(s.Trace, companionTrace{Name: name, Status: "error", Validation: problem})
	s.Transcript = append(s.Transcript, companionToolMessage(call.ID, failure))
}

// Walk the subset of JSON Schema used by the Companion catalog. Use only
// paths from the declared schema, including array indices for trip edits.
func checkCompanionValue(schema map[string]any, value any, path string) *companionArgumentIssue {
	kind, _ := schema["type"].(string)
	if types, ok := schema["type"].([]string); ok {
		if value == nil && slices.Contains(types, "null") {
			return nil
		}
		kind = types[0] // dueAt: string or explicit null to clear the date
	}
	badType := func() *companionArgumentIssue { return issue(path, "type", "Expected "+kind+".") }
	switch kind {
	case "object":
		obj, ok := value.(map[string]any)
		if !ok {
			return badType()
		}
		props, _ := schema["properties"].(map[string]any)
		required, _ := schema["required"].([]string)
		for _, key := range required {
			if _, ok := obj[key]; !ok {
				return issue(path+"."+key, "required", "Supply this required field.")
			}
		}
		for _, key := range slices.Sorted(maps.Keys(obj)) {
			child, known := props[key].(map[string]any)
			if !known {
				return issue(path, "additionalProperties", "Use only these fields: "+strings.Join(slices.Sorted(maps.Keys(props)), ", ")+".")
			}
			if problem := checkCompanionValue(child, obj[key], path+"."+key); problem != nil {
				return problem
			}
		}
	case "array":
		items, ok := value.([]any)
		if !ok {
			return badType()
		}
		if min, ok := schema["minItems"].(int); ok && len(items) < min {
			return issue(path, "minItems", fmt.Sprintf("Supply at least %d items.", min))
		}
		if max, ok := schema["maxItems"].(int); ok && len(items) > max {
			return issue(path, "maxItems", fmt.Sprintf("Supply at most %d items.", max))
		}
		child, _ := schema["items"].(map[string]any)
		for i, item := range items {
			element := fmt.Sprintf("%s[%d]", path, i)
			if problem := checkCompanionValue(child, item, element); problem != nil {
				return problem
			}
			if schema["uniqueItems"] == true && slices.ContainsFunc(items[:i], func(other any) bool { return reflect.DeepEqual(item, other) }) {
				return issue(element, "uniqueItems", "List each item only once.")
			}
		}
	case "string":
		text, ok := value.(string)
		if !ok {
			return badType()
		}
		if options, ok := schema["enum"].([]string); ok && !slices.Contains(options, text) {
			return issue(path, "enum", "Choose one of: "+strings.Join(options, ", ")+".")
		}
		if min, ok := schema["minLength"].(int); ok && len([]rune(strings.TrimSpace(text))) < min {
			return issue(path, "minLength", fmt.Sprintf("Supply at least %d non-padding characters.", min))
		}
		if max, ok := schema["maxLength"].(int); ok && len([]rune(text)) > max {
			return issue(path, "maxLength", fmt.Sprintf("Use at most %d characters.", max))
		}
		if pattern, ok := schema["pattern"].(string); ok {
			if matched, _ := regexp.MatchString(pattern, text); !matched {
				return issue(path, "pattern", "Expected format "+pattern)
			}
		}
	case "integer", "number":
		n, ok := value.(json.Number)
		if !ok {
			return badType()
		}
		if kind == "integer" {
			if _, err := n.Int64(); err != nil {
				return badType()
			}
		}
		f, err := n.Float64()
		if err != nil {
			return badType()
		}
		if min, ok := schema["minimum"].(int); ok && f < float64(min) {
			return issue(path, "minimum", fmt.Sprintf("Use a value of at least %d.", min))
		}
		if max, ok := schema["maximum"].(int); ok && f > float64(max) {
			return issue(path, "maximum", fmt.Sprintf("Use a value no greater than %d.", max))
		}
	case "boolean":
		if _, ok := value.(bool); !ok {
			return badType()
		}
	default:
		return issue(path, "schema", "This parameter has no supported type.")
	}
	return nil
}

// Only lossless representation changes are allowed. Don't guess dates,
// permissions, locations, missing operations or targets from free text.
func canonicalJournal(fields map[string]any) bool {
	changed := false
	switch fields["language"] {
	case "zh", "zh-CN", "zh-SG", "zh-Hans-CN":
		fields["language"] = "zh-Hans"
		changed = true
	case "en-US", "en-GB", "en-AU":
		fields["language"] = "en"
		changed = true
	}
	if fields["view"] == "recent" {
		if _, present := fields["days"]; !present {
			fields["days"] = json.Number("7")
			changed = true
		}
		if s, ok := fields["days"].(string); ok {
			if n, e := strconv.Atoi(s); e == nil && strconv.Itoa(n) == s {
				fields["days"] = json.Number(s)
				changed = true
			}
		}
	}
	return changed
}

// Syntactic checks are shared with tool discovery. Domain checks below
// concern relationships that the model's schema cannot express.
func (s *companionCheckpoint) prepareArguments(name string, raw json.RawMessage, user string) (json.RawMessage, *companionArgumentIssue) {
	var schema map[string]any
	if def := companionToolRegistry[name]; def != nil {
		schema = def.inputSchema
	} else {
		if s.Context.CatalogVersion < 2 && (name == locationTool || name == "recall_memory") {
			return raw, nil
		}
		schema = companionDeviceDefinition(s.Context, name).schema
	}
	var f map[string]any
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if !json.Valid(raw) || dec.Decode(&f) != nil || f == nil {
		return nil, issue("$", "object", "Pass one JSON object with named fields.")
	}
	normalized := name == journalView && canonicalJournal(f)
	if p := checkCompanionValue(schema, f, "$"); p != nil {
		return nil, p
	}
	if p := s.checkArgumentRelations(name, f, user); p != nil {
		return nil, p
	}
	if normalized {
		raw, _ = json.Marshal(f)
	}
	return raw, nil
}

func (s *companionCheckpoint) checkArgumentRelations(name string, f map[string]any, user string) *companionArgumentIssue {
	switch name {
	case journalView:
		if f["view"] != "recent" && f["days"] != nil {
			return issue("$.days", "conflict", "Only recent accepts days. Use overview for counts, day for one date.")
		}
		if f["view"] != "day" && f["date"] != nil {
			return issue("$.date", "conflict", "Only day accepts date. Omit date for recent or overview.")
		}
		if f["view"] == "day" {
			d, _ := f["date"].(string)
			if _, err := time.Parse(time.DateOnly, d); err != nil && d != "today" && d != "yesterday" {
				return issue("$.date", "date", "For day, supply today, yesterday or a valid local YYYY-MM-DD.")
			}
		}
	case briefView:
		clock, _ := f["time"].(string)
		if _, err := time.Parse("15:04", clock); err != nil || len(clock) != 5 {
			return issue("$.time", "time", "Use local HH:mm in 24-hour time.")
		}
		if zone, _ := f["zone"].(string); zone != "" {
			if len(zone) > 100 || zone == "Local" {
				return issue("$.zone", "timezone", "Use an IANA time zone or omit zone.")
			}
			if _, err := time.LoadLocation(zone); err != nil {
				return issue("$.zone", "timezone", "Use an IANA time zone or omit zone.")
			}
		}
	case memoryView:
		if f["action"] == "set_dining_budget" && f["amount"] == nil {
			return issue("$.amount", "required", "Supply the confirmed budget per person in CNY.")
		}
		if f["action"] != "set_dining_budget" && f["amount"] != nil {
			return issue("$.amount", "conflict", "Omit amount for a forget action.")
		}
	case "manage_follow_up":
		_, hasDue := f["dueAt"]
		if f["action"] == "create" {
			if f["title"] == nil {
				return issue("$.title", "required", "Create requires a title from the request.")
			}
			if f["id"] != nil {
				return issue("$.id", "conflict", "Omit id when creating a new follow-up.")
			}
		} else {
			if f["id"] == nil {
				return issue("$.id", "required", "Use an existing active follow-up ID. Never invent one.")
			}
			changed := f["title"] != nil || f["note"] != nil || hasDue
			if f["action"] == "update" && !changed {
				return issue("$", "required", "An update requires at least one changed field.")
			}
			if f["action"] != "update" && changed {
				return issue("$", "conflict", "Complete and cancel only accept action and id.")
			}
		}
		if due, ok := f["dueAt"].(string); ok {
			if _, err := time.Parse(time.RFC3339, due); err != nil {
				return issue("$.dueAt", "date_time", "Include the time and its UTC offset (RFC3339).")
			}
		}
	case "get_recent_routes":
		if since, ok := f["since"].(string); ok {
			if _, err := time.Parse(time.RFC3339, strings.TrimSpace(since)); err != nil {
				return issue("$.since", "date_time", "Use an RFC3339 timestamp with time zone.")
			}
		}
	case "find_local_events":
		var first time.Time
		for _, key := range []string{"from", "to"} {
			if day, ok := f[key].(string); ok {
				d, err := time.Parse(time.DateOnly, day)
				if err != nil {
					return issue("$."+key, "date", "Use a valid calendar day in YYYY-MM-DD format.")
				}
				if key == "from" {
					first = d
				} else if !first.IsZero() && (!d.After(first) || d.Sub(first) > companionEventWindow) {
					return issue("$.to", "date_range", "Choose an end date after from within the supported event window.")
				}
			}
		}
	case "recall_memory":
		if f["from"] != nil || f["to"] != nil {
			start, _ := f["from"].(string)
			end, _ := f["to"].(string)
			from, e1 := time.Parse(time.DateOnly, start)
			to, e2 := time.Parse(time.DateOnly, end)
			if e1 != nil || e2 != nil || from.After(to) {
				return issue("$.from", "date_range", "Supply from and to together as ordered local YYYY-MM-DD dates.")
			}
		}
	case "check_visit_history":
		var evidence strings.Builder
		evidence.WriteString(user)
		for _, msg := range s.Transcript {
			if msg.Role == "tool" {
				evidence.WriteByte(10)
				evidence.WriteString(msg.Content)
			}
		}
		text := strings.ToLower(evidence.String())
		places, _ := f["places"].([]any)
		for i, v := range places {
			label, _ := v.(string)
			if !strings.Contains(text, strings.ToLower(strings.TrimSpace(label))) {
				return issue(fmt.Sprintf("$.places[%d]", i), "evidence", "Use only labels from this request or earlier tool evidence.")
			}
		}
	}
	return nil
}
