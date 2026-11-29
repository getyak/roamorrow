package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"strings"
	"time"
	"unicode"
)

const (
	dailyBriefDateLayout = "2006-01-02"
	dailyBriefVisitLimit = 30
)

type dailyBriefVisit struct {
	City             string     `json:"city,omitempty"`
	District         string     `json:"district,omitempty"`
	StartedAt        time.Time  `json:"startedAt"`
	EndedAt          *time.Time `json:"endedAt,omitempty"`
	TimeQuality      string     `json:"timeQuality"`
	OverlapsDayStart bool       `json:"overlapsDayStart,omitempty"`
	OverlapsDayEnd   bool       `json:"overlapsDayEnd,omitempty"`
}

type dailyBriefYesterday struct {
	Date            string            `json:"date"`
	Coverage        string            `json:"coverage"`
	Source          string            `json:"source,omitempty"`
	ObservedThrough *time.Time        `json:"observedThrough,omitempty"`
	Visits          []dailyBriefVisit `json:"visits"`
}

type dailyBriefSuggestion struct {
	Kind   string `json:"kind"`
	Text   string `json:"text"`
	Source string `json:"source"`
}

type dailyBriefCafe struct {
	ID             string `json:"id"`
	Name           string `json:"name"`
	Address        string `json:"address,omitempty"`
	MapsURL        string `json:"mapsURL,omitempty"`
	Source         string `json:"source"`
	AttributionURL string `json:"attributionURL,omitempty"`
}

type dailyBriefContent struct {
	Yesterday   dailyBriefYesterday    `json:"yesterday"`
	Suggestions []dailyBriefSuggestion `json:"suggestions"`
	Cafes       []dailyBriefCafe       `json:"cafes"`
	Missing     []string               `json:"missing"`
}

type dailyBriefRequest struct {
	localDate         string
	timeZone          string
	destination       string
	includeFootprints bool
	cutoff            time.Time
}

type dailyBriefFootprintReader func(context.Context, footprintDayQuery) ([]footprintDayVisit, bool, error)

type dailyBriefCafeProvider interface {
	FindDailyBriefCafes(context.Context, string) ([]dailyBriefCafe, error)
}

// The ranker receives public venue facts and reduced aggregate evidence.
// It can only select an existing venue, so its reply cannot add factual claims.
type dailyBriefRankingInput struct {
	LocalDate         string           `json:"localDate"`
	TimeZone          string           `json:"timeZone"`
	Destination       string           `json:"destination"`
	FootprintCoverage string           `json:"footprintCoverage"`
	VisitCount        int              `json:"visitCount"`
	Cafes             []dailyBriefCafe `json:"cafes"`
}

type dailyBriefSuggestionRanker interface {
	RankDailyBrief(context.Context, dailyBriefRankingInput) (string, error)
}

func (s *Server) buildDailyBrief(ctx context.Context, db *sql.DB, owner, localDate, timeZone, destination string, includeFootprints bool) (json.RawMessage, error) {
	input := dailyBriefRequest{
		localDate: localDate, timeZone: timeZone, destination: destination,
		includeFootprints: includeFootprints, cutoff: s.now().UTC(),
	}
	var read dailyBriefFootprintReader
	if db != nil {
		read = func(ctx context.Context, query footprintDayQuery) ([]footprintDayVisit, bool, error) {
			start, end, err := query.interval()
			if err != nil {
				return nil, false, err
			}
			items, _, cursor, err := queryFootprintDayVisits(ctx, db, owner, query, start, end, false)
			return items, cursor != nil, err
		}
	}
	content, err := composeDailyBrief(ctx, input, read, s.dailyBriefCafes, s.dailyBriefRanker)
	if err != nil {
		return nil, err
	}
	return json.Marshal(content)
}

func composeDailyBrief(ctx context.Context, input dailyBriefRequest, read dailyBriefFootprintReader,
	cafes dailyBriefCafeProvider, ranker dailyBriefSuggestionRanker) (dailyBriefContent, error) {
	if err := ctx.Err(); err != nil {
		return dailyBriefContent{}, err
	}
	today, err := time.Parse(dailyBriefDateLayout, input.localDate)
	if err != nil || today.Year() < 2 || today.Year() >= 9999 {
		return dailyBriefContent{}, errors.New("invalid daily brief date")
	}
	if _, _, err := (footprintDayQuery{Date: input.localDate, TimeZone: input.timeZone}).interval(); err != nil {
		return dailyBriefContent{}, err
	}
	yesterday := today.AddDate(0, 0, -1).Format(dailyBriefDateLayout)
	content := dailyBriefContent{
		Yesterday:   dailyBriefYesterday{Date: yesterday, Coverage: "unknown", Visits: []dailyBriefVisit{}},
		Suggestions: []dailyBriefSuggestion{},
		Cafes:       []dailyBriefCafe{},
		Missing:     []string{},
	}
	loadDailyBriefFootprints(ctx, input, read, &content)
	if err := ctx.Err(); err != nil {
		return dailyBriefContent{}, err
	}
	addDailyBriefSuggestions(ctx, input, cafes, ranker, &content)
	return content, ctx.Err()
}

func loadDailyBriefFootprints(ctx context.Context, input dailyBriefRequest, read dailyBriefFootprintReader, content *dailyBriefContent) {
	if !input.includeFootprints {
		content.Missing = append(content.Missing, "footprints_opt_out")
		return
	}
	if read == nil {
		content.Missing = append(content.Missing, "footprints_unavailable")
		return
	}
	query := footprintDayQuery{Date: content.Yesterday.Date, TimeZone: input.timeZone, Limit: dailyBriefVisitLimit}
	start, end, err := query.interval()
	if err != nil {
		content.Missing = append(content.Missing, "footprints_date_unavailable")
		return
	}
	cutoff := input.cutoff.UTC()
	query.receivedThrough = &cutoff
	visits, truncated, err := read(ctx, query)
	if err != nil {
		content.Missing = append(content.Missing, "footprints_unavailable")
		return
	}
	content.Yesterday.Source = "synced_footprints"
	content.Yesterday.ObservedThrough = &cutoff
	for _, visit := range visits {
		if !visit.Arrival.Before(end) || (visit.Arrival.Before(start) && (visit.Departure == nil || !visit.Departure.After(start))) {
			continue
		}
		projected := dailyBriefVisit{
			City: cleanDailyBriefText(visit.City, 100), District: cleanDailyBriefText(visit.District, 100),
			StartedAt: visit.Arrival.UTC(), TimeQuality: "estimated",
		}
		if visit.Arrival.Before(start) {
			projected.StartedAt = start
			projected.OverlapsDayStart = true
		}
		if visit.Departure != nil && !visit.Departure.Before(projected.StartedAt) {
			left := visit.Departure.UTC()
			if left.After(end) {
				left = end
				projected.OverlapsDayEnd = true
			}
			projected.EndedAt = &left
		}
		content.Yesterday.Visits = append(content.Yesterday.Visits, projected)
	}
	if len(content.Yesterday.Visits) == 0 {
		content.Missing = append(content.Missing, "footprints_no_synced_visits")
		return
	}
	content.Yesterday.Coverage = "partial"
	content.Missing = append(content.Missing, "footprints_coverage_partial")
	if truncated {
		content.Missing = append(content.Missing, "footprints_truncated")
	}
}

func addDailyBriefSuggestions(ctx context.Context, input dailyBriefRequest, cafes dailyBriefCafeProvider,
	ranker dailyBriefSuggestionRanker, content *dailyBriefContent) {
	destination := cleanDailyBriefText(input.destination, 100)
	if destination == "" {
		content.Missing = append(content.Missing, "destination_not_selected")
		return
	}
	content.Suggestions = append(content.Suggestions, dailyBriefSuggestion{
		Kind: "explore_destination", Text: "Plan today's outing around " + destination + ".", Source: "chosen_destination",
	})
	if cafes == nil {
		content.Missing = append(content.Missing, "cafe_provider_unavailable")
		return
	}
	candidates, err := cafes.FindDailyBriefCafes(ctx, destination)
	if ctx.Err() != nil {
		return
	}
	if err != nil {
		missing := "cafe_provider_unavailable"
		switch {
		case errors.Is(err, errDailyBriefAreaAmbiguous):
			missing = "destination_ambiguous"
		case errors.Is(err, errDailyBriefAreaNotFound):
			missing = "destination_unmatched"
		}
		content.Missing = append(content.Missing, missing)
		return
	}
	if len(candidates) == 0 {
		content.Missing = append(content.Missing, "cafe_no_results")
		return
	}
	chosen := candidates[0]
	if ranker != nil && len(candidates) > 1 {
		facts := dailyBriefRankingInput{
			LocalDate: input.localDate, TimeZone: input.timeZone, Destination: destination,
			FootprintCoverage: content.Yesterday.Coverage, VisitCount: len(content.Yesterday.Visits),
			Cafes: append([]dailyBriefCafe(nil), candidates...),
		}
		if id, err := ranker.RankDailyBrief(ctx, facts); err == nil {
			for _, candidate := range candidates {
				if id == candidate.ID {
					chosen = candidate
					break
				}
			}
		}
	}
	content.Cafes = append(content.Cafes, chosen)
	content.Suggestions = append(content.Suggestions, dailyBriefSuggestion{
		Kind: "cafe_option", Text: "Consider " + chosen.Name + " for a coffee stop.", Source: chosen.Source,
	})
}

func cleanDailyBriefText(input string, limit int) string {
	visible := strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.In(r, unicode.Cf) {
			return ' '
		}
		return r
	}, input)
	text := strings.Join(strings.Fields(visible), " ")
	chars := []rune(text)
	if len(chars) > limit {
		return strings.TrimSpace(string(chars[:limit]))
	}
	return text
}
