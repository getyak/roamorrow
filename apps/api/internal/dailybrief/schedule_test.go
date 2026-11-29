package dailybrief

import (
	"errors"
	"testing"
	"time"
)

func TestNextRunAtKeepsNineLocalThroughDST(t *testing.T) {
	settings := Settings{LocalTime: "09:00", TimeZone: "America/New_York", Enabled: true}
	for _, test := range []struct{ after, want string }{
		{"2026-03-07T14:00:00Z", "2026-03-08T13:00:00Z"},
		{"2026-10-31T13:00:00Z", "2026-11-01T14:00:00Z"},
		{"2026-11-02T13:59:59Z", "2026-11-02T14:00:00Z"},
	} {
		got, err := NextRunAt(settings, parseTime(t, test.after))
		if err != nil || !got.Equal(parseTime(t, test.want)) {
			t.Errorf("after %s: got %v, %v; want %s", test.after, got, err, test.want)
		}
	}
}

func TestNextRunAtHandlesLocalClockGapAndFold(t *testing.T) {
	for _, test := range []struct{ local, after, want string }{
		{"02:30", "2026-03-08T05:00:00Z", "2026-03-08T07:00:00Z"},
		{"01:30", "2026-11-01T04:00:00Z", "2026-11-01T05:30:00Z"},
		{"01:30", "2026-11-01T05:30:00Z", "2026-11-02T06:30:00Z"},
	} {
		settings := Settings{LocalTime: test.local, TimeZone: "America/New_York", Enabled: true}
		got, err := NextRunAt(settings, parseTime(t, test.after))
		if err != nil || !got.Equal(parseTime(t, test.want)) {
			t.Errorf("local %s after %s: got %v, %v; want %s", test.local, test.after, got, err, test.want)
		}
	}
}

func TestValidateSettingsRejectsInvalidTimeZoneTimeAndDestination(t *testing.T) {
	for _, settings := range []Settings{
		{LocalTime: "9:01", TimeZone: "Asia/Shanghai"},
		{LocalTime: "24:00", TimeZone: "UTC"},
		{LocalTime: "09:00", TimeZone: "Local"},
		{LocalTime: "09:00", TimeZone: "Fake/TimeZone"},
		{LocalTime: "09:00", TimeZone: "UTC", Destination: "Paris\nInjected text"},
	} {
		if _, err := ValidateSettings(settings); !errors.Is(err, ErrInvalid) {
			t.Errorf("got %v for invalid settings %+v", err, settings)
		}
	}
}

func parseTime(t *testing.T, text string) time.Time {
	t.Helper()
	value, err := time.Parse(time.RFC3339, text)
	if err != nil {
		t.Fatal(err)
	}
	return value
}
