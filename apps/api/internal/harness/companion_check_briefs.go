package harness

import (
	"context"
	"encoding/json"
	"time"

	"github.com/gin-gonic/gin"
)

// recentBriefSummaries is what the daily brief already told this traveler, so
// a wake-up can add value instead of saying the same thing a second time.
// Bounded on purpose: no raw report and no visit trail.
func (s *Server) recentBriefSummaries(ctx context.Context, owner string, now time.Time) ([]gin.H, error) {
	if s.dailyBrief == nil {
		return nil, nil
	}
	reports, err := s.dailyBrief.store.ListReports(ctx, owner, 2)
	if err != nil {
		return nil, err
	}
	out := []gin.H{}
	for _, report := range reports {
		if now.Sub(report.CreatedAt) > 36*time.Hour {
			continue
		}
		var content dailyBriefContent
		if json.Unmarshal(report.Content, &content) != nil {
			continue
		}
		suggestions := []string{}
		for _, v := range content.Suggestions {
			if len(suggestions) == 5 {
				break
			}
			if text := cleanDailyBriefText(v.Text, 200); text != "" {
				suggestions = append(suggestions, text)
			}
		}
		cafes := []string{}
		for _, v := range content.Cafes {
			if len(cafes) == 3 {
				break
			}
			if name := cleanDailyBriefText(v.Name, 100); name != "" {
				cafes = append(cafes, name)
			}
		}
		out = append(out, gin.H{
			"at": report.CreatedAt, "localDate": report.LocalDate,
			"destination": cleanDailyBriefText(report.Destination, 100),
			"coverage":    content.Yesterday.Coverage,
			"suggestions": suggestions, "cafes": cafes,
		})
	}
	return out, nil
}
