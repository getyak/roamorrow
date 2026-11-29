package dailybrief

import (
	"encoding/json"
	"errors"
	"regexp"
	"strings"
	"time"
	_ "time/tzdata"
	"unicode"
	"unicode/utf8"
)

var (
	ErrInvalid  = errors.New("invalid daily brief input")
	ErrNotFound = errors.New("daily brief not found")
	ErrConflict = errors.New("daily brief revision conflict")
	ErrStale    = errors.New("daily brief claim is stale")
)

const LateWindow = 2 * time.Hour

var uuidPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

type Settings struct {
	LocalTime         string `json:"localTime"`
	TimeZone          string `json:"timeZone"`
	Destination       string `json:"destination"`
	IncludeFootprints bool   `json:"includeFootprints"`
	Notify            bool   `json:"notify"`
	Enabled           bool   `json:"enabled"`
}

type Schedule struct {
	ID string `json:"id"`
	Settings
	Revision  int64      `json:"revision"`
	NextRunAt *time.Time `json:"nextRunAt"`
}

type Occurrence struct {
	Schedule
	OwnerID        string
	LocalDate      string
	DueAt          time.Time
	ClaimToken     string
	FootprintEpoch int64
}

type Report struct {
	ID          string          `json:"id"`
	ScheduleID  string          `json:"scheduleId,omitempty"`
	LocalDate   string          `json:"localDate"`
	TimeZone    string          `json:"timeZone"`
	Destination string          `json:"destination"`
	Content     json.RawMessage `json:"content"`
	CreatedAt   time.Time       `json:"createdAt"`
}

func ValidID(id string) bool {
	return uuidPattern.MatchString(id)
}

func ValidateSettings(settings Settings) (Settings, error) {
	local, err := time.Parse("15:04", settings.LocalTime)
	if err != nil || local.Format("15:04") != settings.LocalTime {
		return Settings{}, ErrInvalid
	}
	if _, err := loadLocation(settings.TimeZone); err != nil {
		return Settings{}, err
	}
	settings.Destination = strings.TrimSpace(settings.Destination)
	if utf8.RuneCountInString(settings.Destination) > 120 ||
		strings.ContainsFunc(settings.Destination, unicode.IsControl) {
		return Settings{}, ErrInvalid
	}
	return settings, nil
}

func loadLocation(zone string) (*time.Location, error) {
	if zone == "" || zone == "Local" || len(zone) > 64 {
		return nil, ErrInvalid
	}
	location, err := time.LoadLocation(zone)
	if err != nil {
		return nil, ErrInvalid
	}
	return location, nil
}

// NextRunAt returns the first scheduled instant strictly after after. During
// a local clock gap it uses the first remaining minute on that date. During
// a fold it chooses the first occurrence of the local time.
func NextRunAt(settings Settings, after time.Time) (time.Time, error) {
	settings, err := ValidateSettings(settings)
	if err != nil {
		return time.Time{}, err
	}
	location, err := loadLocation(settings.TimeZone)
	if err != nil {
		return time.Time{}, err
	}
	target, _ := time.Parse("15:04", settings.LocalTime)
	year, month, day := after.In(location).Date()
	civilDate := time.Date(year, month, day, 0, 0, 0, 0, time.UTC)
	for attempt := 0; attempt < 3; attempt++ {
		candidate, found := clockOnDate(civilDate, target.Hour()*60+target.Minute(), location)
		if found && candidate.After(after) {
			return candidate, nil
		}
		civilDate = civilDate.AddDate(0, 0, 1)
	}
	return time.Time{}, ErrInvalid
}

func clockOnDate(date time.Time, minutes int, location *time.Location) (time.Time, bool) {
	// Inspect actual instants in order. Local construction with time.Date
	// alone leaves the choice of DST side unspecified.
	start := date.Add(-15 * time.Hour)
	end := date.Add(39 * time.Hour)
	for candidate := start; candidate.Before(end); candidate = candidate.Add(time.Minute) {
		local := candidate.In(location)
		year, month, day := local.Date()
		if year == date.Year() && month == date.Month() && day == date.Day() &&
			local.Hour()*60+local.Minute() >= minutes {
			return candidate, true
		}
	}
	return time.Time{}, false
}
