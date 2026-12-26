package harness

import (
	"context"
	"encoding/json"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
	"github.com/gin-gonic/gin"
)

// checkBrief is one daily brief written for this traveler, with what is
// known about whether it reached a device.
type checkBrief struct {
	at          time.Time
	localDate   string
	destination string
	coverage    string
	suggestions []string
	cafes       []string
	reached     bool
	state       string
}

// briefDelivery says what is known about one brief's arrival, from the
// delivery rows it left behind. Several devices may have been tried, so the
// strongest answer wins. A brief whose alert is still on its way counts as
// reached, for the same reason an alert of this conversation does: nothing
// is said a second time behind a copy that is still travelling. A brief
// whose arrival nobody knows does not: the brief path never replays an
// ambiguous send either, and this wake-up is another channel, so saying it
// here is how the promise gets kept.
func briefDelivery(statuses []string) (bool, string) {
	var onItsWay, unknown, failed bool
	for _, status := range statuses {
		switch status {
		case dailybrief.DeliveryAccepted:
			return true, "its alert was accepted for a device"
		case dailybrief.DeliveryPending, "sending":
			onItsWay = true
		case dailybrief.DeliveryUnknown:
			unknown = true
		case dailybrief.DeliveryFailed, dailybrief.DeliverySkipped:
			failed = true
		}
	}
	switch {
	case onItsWay:
		return true, "its alert is on its way to a device"
	case unknown:
		return false, "its alert may already have reached a device"
	case failed:
		return false, "its alert never reached a device"
	}
	return false, "it was never sent as an alert"
}

// briefStatuses reads the delivery rows one report left behind.
func (s *Server) briefStatuses(ctx context.Context, owner, reportID string) ([]string, error) {
	if s.domainDB == nil {
		return nil, nil
	}
	rows, err := s.domainDB.QueryContext(ctx, `SELECT status FROM harness.daily_brief_outbox WHERE owner_id=$1 AND report_id=$2`, owner, reportID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var status string
		if err = rows.Scan(&status); err != nil {
			return nil, err
		}
		out = append(out, status)
	}
	return out, rows.Err()
}

// recentBriefs is what the daily brief wrote for this traveler recently,
// with what is known about whether each one reached a device. Bounded on
// purpose: no raw report and no visit trail.
func (s *Server) recentBriefs(ctx context.Context, owner string, now time.Time) ([]checkBrief, error) {
	if s.dailyBrief == nil {
		return nil, nil
	}
	reports, err := s.dailyBrief.store.ListReports(ctx, owner, 2)
	if err != nil {
		return nil, err
	}
	out := []checkBrief{}
	for _, report := range reports {
		if now.Sub(report.CreatedAt) > 36*time.Hour {
			continue
		}
		var content dailyBriefContent
		if json.Unmarshal(report.Content, &content) != nil {
			continue
		}
		statuses, err := s.briefStatuses(ctx, owner, report.ID)
		if err != nil {
			return nil, err
		}
		brief := checkBrief{
			at: report.CreatedAt, localDate: report.LocalDate,
			destination: cleanDailyBriefText(report.Destination, 100),
			coverage:    content.Yesterday.Coverage,
			suggestions: []string{}, cafes: []string{},
		}
		for _, v := range content.Suggestions {
			if len(brief.suggestions) == 5 {
				break
			}
			if text := cleanDailyBriefText(v.Text, 200); text != "" {
				brief.suggestions = append(brief.suggestions, text)
			}
		}
		for _, v := range content.Cafes {
			if len(brief.cafes) == 3 {
				break
			}
			if name := cleanDailyBriefText(v.Name, 100); name != "" {
				brief.cafes = append(brief.cafes, name)
			}
		}
		brief.reached, brief.state = briefDelivery(statuses)
		out = append(out, brief)
	}
	return out, nil
}

// recentBriefSummaries is the model's view of those briefs: what each one
// suggested, and whether it can be taken to have been said.
func (s *Server) recentBriefSummaries(ctx context.Context, owner string, now time.Time) ([]gin.H, error) {
	briefs, err := s.recentBriefs(ctx, owner, now)
	if err != nil {
		return nil, err
	}
	out := []gin.H{}
	for _, b := range briefs {
		out = append(out, gin.H{
			"at": b.at, "localDate": b.localDate, "destination": b.destination,
			"coverage": b.coverage, "suggestions": b.suggestions, "cafes": b.cafes,
			"reached": b.reached, "delivery": b.state,
		})
	}
	return out, nil
}
