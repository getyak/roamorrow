package harness

import (
	"encoding/json"
	"testing"
	"time"
)

// TestCompanionCursorCarriesTheRowIdentity: the cursor of a feed carries the
// row identity, so the rows of one batch, which share their created_at, are
// never skipped. A plain timestamp is still accepted for the clients that
// send one.
func TestCompanionCursorCarriesTheRowIdentity(t *testing.T) {
	at := time.Date(2026, 12, 12, 2, 0, 0, 0, time.UTC)
	const id = "22222222-2222-4222-8222-222222222222"
	encoded := encodeCompanionCursor(at, id)
	if encoded == at.Format(time.RFC3339Nano) {
		t.Fatal("the cursor must not be a plain timestamp")
	}
	cursor, ok := decodeCompanionCursor(encoded)
	if !ok {
		t.Fatal("the cursor must be readable")
	}
	if !cursor.CreatedAt.Equal(at) || cursor.ID != id {
		t.Fatalf("unexpected cursor %+v", cursor)
	}
	legacy, ok := decodeCompanionCursor(at.Format(time.RFC3339Nano))
	if !ok {
		t.Fatal("a plain timestamp must stay accepted")
	}
	if !legacy.CreatedAt.Equal(at) || legacy.ID != "" {
		t.Fatalf("unexpected legacy cursor %+v", legacy)
	}
	if _, ok := decodeCompanionCursor("not a cursor"); ok {
		t.Fatal("a broken cursor must be rejected")
	}
}

// TestCompanionEventBucketFollowsTheSignal: the dedupe bucket of an event
// follows the instant its signal started. One stay that is detected on both
// sides of a bucket boundary stays one event.
func TestCompanionEventBucketFollowsTheSignal(t *testing.T) {
	before := time.Date(2026, 12, 12, 1, 0, 0, 0, time.UTC)
	after := before.Add(companionEventDedupeWindow)
	if companionEventBucket(before) == companionEventBucket(after) {
		t.Fatal("the fixture must cross a bucket boundary")
	}
	signal := before.Add(time.Hour)
	if companionEventBucket(signal) != companionEventBucket(before) {
		t.Fatal("the bucket must follow the signal")
	}
	detected := after.Add(time.Hour)
	if companionEventBucket(detected) == companionEventBucket(signal) {
		t.Fatal("the fixture must be detected in another bucket")
	}
}

func TestCompanionSignalRetainsOnlyTimeZoneFromLegacyPayload(t *testing.T) {
	signal := companionSignal{
		PlaceName: "private stop", Latitude: 38.1, Longitude: -121.9, SpeedMPS: 1.5,
		Metadata: map[string]any{"timezone": "Asia/Singapore", "label": "private label"},
	}
	payload, err := signal.eventMetadata()
	if err != nil {
		t.Fatal(err)
	}
	var restored companionSignal
	if json.Unmarshal(payload, &restored) != nil || restored.Metadata["timezone"] != "Asia/Singapore" {
		t.Fatal("quiet-hours zone was not preserved")
	}
	if string(payload) != `{"metadata":{"timezone":"Asia/Singapore"}}` {
		t.Fatal("private location data must be discarded before encryption")
	}
	signal.Metadata["timezone"] = "private stop"
	if payload, err := signal.eventMetadata(); err != nil || string(payload) != `{"metadata":{"timezone":""}}` {
		t.Fatal("invalid time zone must not be persisted as user-supplied text")
	}
}
