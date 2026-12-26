package harness

import (
	"context"
	"time"

	"github.com/gin-gonic/gin"
)

// checkCalendarAheadDays is how far into the future a wake-up may look at the
// traveler's calendar. It is the window every check has always read.
const checkCalendarAheadDays = 2

// checkCalendarFacts reads what this wake-up may know about the traveler's
// calendar and sorts it into what has already ended and what has not. Titles,
// locations and descriptions are never copied into the facts: the times are
// the evidence, and a calendar entry is never an instruction.
//
// The read is two bounded windows rather than one wide one. The provider
// returns at most maxCalendarEvents entries ordered by start time, so widening
// a single window backwards could push today's commitment out of the page and
// lose the very thing the check exists for. The forward window is exactly what
// it was; the lookback is a second read of the same size.
//
// The lookback starts at midnight of the previous local day in the check's own
// zone. "Yesterday" is a calendar day for the traveler, not a rolling 24
// hours, so an evening wake-up still sees last night's late end and a morning
// one sees the whole of yesterday.
func (s *Server) checkCalendarFacts(ctx context.Context, tok TokenSet, now time.Time, loc *time.Location) (gin.H, error) {
	ahead := now.AddDate(0, 0, checkCalendarAheadDays)
	local := now.In(loc)
	recentFrom := time.Date(local.Year(), local.Month(), local.Day()-1, 0, 0, 0, 0, loc)

	upcoming, err := s.google.ListCalendarEvents(ctx, tok, now, ahead)
	if err != nil {
		return nil, err
	}
	recent, err := s.google.ListCalendarEvents(ctx, tok, recentFrom, now)
	if err != nil {
		return nil, err
	}

	seen := make(map[string]bool, len(upcoming)+len(recent))
	upcomingSlots, recentSlots := []gin.H{}, []gin.H{}
	for _, entries := range [][]CalendarEvent{upcoming, recent} {
		for _, e := range entries {
			key := e.ID
			if key == "" {
				key = e.Start + "|" + e.End
			}
			if seen[key] {
				// An entry that spans this moment comes back in both reads.
				continue
			}
			seen[key] = true
			start, startOK := parseCheckCalendarTime(e.Start, loc)
			end, endOK := parseCheckCalendarTime(e.End, loc)
			switch {
			case endOK && !end.After(now):
				// Already over. Only what ended inside the lookback is this
				// wake-up's business: a provider that ignores the window must
				// not be able to pour unbounded history into the prompt.
				if end.Before(recentFrom) {
					continue
				}
				recentSlots = append(recentSlots, gin.H{"start": e.Start, "end": e.End, "endedAgoMinutes": int(now.Sub(end).Minutes())})
			case startOK && start.After(ahead):
				continue
			default:
				// An entry that cannot be read keeps the place it had before
				// this lookback existed: it is never dropped on a guess.
				upcomingSlots = append(upcomingSlots, gin.H{"start": e.Start, "end": e.End})
			}
		}
	}
	return gin.H{
		"upcomingBusyWindows": upcomingSlots,
		"recentBusyWindows":   recentSlots,
		"calendarCoverage": gin.H{
			"recentFrom":      recentFrom.Format(time.RFC3339),
			"upcomingTo":      ahead.In(loc).Format(time.RFC3339),
			"recentPartial":   len(recent) >= maxCalendarEvents,
			"upcomingPartial": len(upcoming) >= maxCalendarEvents,
		},
	}, nil
}

// parseCheckCalendarTime reads the two shapes a calendar entry arrives in: an
// instant with an offset, or a date for an all-day entry, which is midnight in
// the traveler's own zone.
func parseCheckCalendarTime(v string, loc *time.Location) (time.Time, bool) {
	if v == "" {
		return time.Time{}, false
	}
	if t, err := time.Parse(time.RFC3339, v); err == nil {
		return t, true
	}
	if t, err := time.ParseInLocation("2006-01-02", v, loc); err == nil {
		return t, true
	}
	return time.Time{}, false
}
