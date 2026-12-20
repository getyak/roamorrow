package harness

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"
)

func TestTripToolsRequireDeviceAndPrivateResume(t *testing.T) {
	legacy := companionTurnContext{DeviceTools: []string{"plan_route"}}
	if strings.Contains(companionSystemPrompt(legacy, nil, companionOfferedDeviceTools(legacy)), tripDraft) {
		t.Fatal("legacy phone was promised a draft")
	}
	for _, name := range tripTools {
		def := companionDeviceTools[name]
		schema, err := json.Marshal(def.schema)
		if err != nil || def.presentation || def.name != name || strings.Contains(string(schema), "approve") {
			t.Fatalf("invalid %s", name)
		}
	}
	for _, name := range []string{tripPace, tripRead} {
		state := companionCheckpoint{Context: companionTurnContext{DeviceTools: tripTools}}
		state.recordDeviceReceipt(name, json.RawMessage(`{"status":"partial"}`))
		saved, _ := json.Marshal(state)
		var resumed companionCheckpoint
		if err := json.Unmarshal(saved, &resumed); err != nil {
			t.Fatal(err)
		}
		s := &Server{}
		if !resumed.Context.PrivateEvidence || slices.ContainsFunc(s.availableCompanionTools(resumed.Context), publicCompanionLookup) ||
			!slices.Contains(companionOfferedDeviceTools(resumed.Context), tripEdit) {
			t.Fatal("private restart lost trip editing or reopened public search")
		}
	}
}
