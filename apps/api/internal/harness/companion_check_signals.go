package harness

import (
	"time"

	"github.com/gin-gonic/gin"
)

// What one observation source can and cannot establish. The model decides
// what to do with a signal; this only keeps it from reading more into the
// signal than the signal holds. Same coordinates are not a confirmed stay,
// a time zone change is not a border, and speed is not a transport mode.
func checkSourceMeaning(source string) string {
	switch source {
	case "visit":
		return "an operating system estimate that the device stayed in one place"
	case "location":
		return "a location sample"
	case "timezone":
		return "the device time zone changed"
	case "activity":
		return "a motion classification from the device"
	default:
		return "an unspecified device signal"
	}
}

func checkSourceLimits(source string) []string {
	limits := []string{"identical coordinates do not prove the traveler sat still"}
	switch source {
	case "visit":
		limits = append(limits, "a visit is an estimate, not a confirmed stay")
	case "timezone":
		limits = append(limits, "a time zone change alone does not establish a border crossing")
	case "activity":
		limits = append(limits, "a motion class does not establish a transport mode; speed alone cannot prove a boat or a flight")
	}
	return limits
}

// checkSignal describes one observation with its provenance, its age and its
// limits, so a wake-up can weigh evidence instead of trusting a stage name.
func checkSignal(obs *checkObservation, now time.Time) gin.H {
	if obs == nil {
		return nil
	}
	age := int64(now.Sub(obs.Observed).Seconds())
	if age < 0 {
		age = 0
	}
	return gin.H{
		"source":              obs.Source,
		"sourceMeaning":       checkSourceMeaning(obs.Source),
		"observedAgeSeconds":  age,
		"stageElapsedSeconds": int64(obs.Observed.Sub(obs.Start).Seconds()),
		"cannotEstablish":     checkSourceLimits(obs.Source),
	}
}
