package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"time"
	_ "time/tzdata" // The production Alpine image has no system zoneinfo.

	"github.com/gin-gonic/gin"
)

var footprintDaySchema = gin.H{
	"date":      gin.H{"type": "string", "format": "date", "description": "Calendar date, YYYY-MM-DD"},
	"time_zone": gin.H{"type": "string", "description": "IANA time zone such as Asia/Shanghai"},
	"cursor":    gin.H{"type": "string"},
	"limit":     gin.H{"type": "integer", "minimum": 1, "maximum": 100},
}

type footprintDayQuery struct {
	Date     string `json:"date"`
	TimeZone string `json:"time_zone"`
	Cursor   string `json:"cursor"`
	Limit    int    `json:"limit"`

	receivedThrough *time.Time
}

// Elapsed time across all closed intervals, clipped to the requested day.
// Intersecting records can refer to different places. Preserve every source
// observation and never attribute their combined duration to a venue.
type footprintVisitSummary struct {
	Records           int64 `json:"records"`
	UnknownDepartures int64 `json:"unknown_departures"`
	UnionSeconds      int64 `json:"union_seconds"`
	OvercountSeconds  int64 `json:"overcount_seconds"`
	latestReceived    *time.Time
}

type footprintDayVisit struct {
	ArrivalLocal         time.Time   `json:"arrival_local"`
	DepartureLocal       *time.Time  `json:"departure_local,omitempty"`
	DepartureStatus      string      `json:"departure_status"`
	PlaceEvidence        string      `json:"place_evidence"`
	AccuracyMeters       *float64    `json:"accuracy_meters,omitempty"`
	OverlapsPriorVisit   bool        `json:"overlaps_prior_visit"`
	Arrival              time.Time   `json:"arrival"`
	Departure            *time.Time  `json:"departure,omitempty"`
	City                 string      `json:"city,omitempty"`
	District             string      `json:"district,omitempty"`
	TimeQuality          string      `json:"time_quality"`
	Label                string      `json:"label,omitempty"`
	ConfirmedPurpose     string      `json:"confirmed_purpose,omitempty"`
	Coordinates          *[2]float64 `json:"coordinates,omitempty"`
	DurationSeconds      *int64      `json:"duration_seconds,omitempty"`
	DurationInDaySeconds *int64      `json:"duration_in_day_seconds,omitempty"`
}

func (q footprintDayQuery) interval() (time.Time, time.Time, error) {
	const format = "2006-01-02"
	invalid := errors.New("provide a valid calendar date and IANA time zone")
	if q.TimeZone == "" || q.TimeZone == "Local" || len(q.TimeZone) > 100 || len(q.Date) != len(format) {
		return time.Time{}, time.Time{}, invalid
	}
	location, err := time.LoadLocation(q.TimeZone)
	if err != nil {
		return time.Time{}, time.Time{}, invalid
	}
	civilDate, err := time.Parse(format, q.Date)
	if err != nil || civilDate.Year() < 1 || civilDate.Year() == 9999 {
		return time.Time{}, time.Time{}, invalid
	}
	start := footprintCivilBoundary(civilDate, location)
	if start.In(location).Format(format) != q.Date {
		return time.Time{}, time.Time{}, invalid
	}
	end := footprintCivilBoundary(civilDate.AddDate(0, 0, 1), location)
	return start, end, nil
}

// civilDate encodes the wall date with a UTC location. Check the constant-offset
// segments near its midnight to handle jumps at midnight and repeated midnights.
func footprintCivilBoundary(civilDate time.Time, location *time.Location) time.Time {
	for current := civilDate.Add(-48 * time.Hour); ; {
		local := current.In(location)
		_, offset := local.Zone()
		_, nextZone := local.ZoneBounds()
		candidate := civilDate.Add(-time.Duration(offset) * time.Second)
		if current.After(candidate) {
			candidate = current
		}
		if nextZone.IsZero() || candidate.Before(nextZone) {
			return candidate.UTC()
		}
		current = nextZone
	}
}

func (s *Server) readFootprintDay(ctx context.Context, db *sql.DB, owner string, args json.RawMessage) (gin.H, error) {
	var input footprintDayQuery
	if json.Unmarshal(args, &input) != nil || input.Limit < 0 || input.Limit > 100 {
		return nil, errors.New("invalid footprint day query")
	}
	start, end, err := input.interval()
	if err != nil {
		return nil, err
	}
	items, stats, nextCursor, err := queryFootprintDayVisits(ctx, db, owner, input, start, end, false)
	if err != nil {
		return nil, err
	}
	coverage := "unknown"
	if len(items) > 0 {
		coverage = "partial"
	}
	// A server receipt does not prove that the phone recorded or uploaded an entire day.
	result := gin.H{"date": input.Date, "time_zone": input.TimeZone, "visits": items,
		"coverage": coverage, "latest_received_at": stats.latestReceived, "next_cursor": nextCursor}
	if input.Cursor == "" {
		result["visit_summary"] = stats
	}
	return result, nil
}

type footprintDayQuerier interface {
	QueryContext(context.Context, string, ...any) (*sql.Rows, error)
}

func queryFootprintDayVisits(ctx context.Context, db footprintDayQuerier, owner string, input footprintDayQuery,
	start, end time.Time, detailed bool) ([]footprintDayVisit, *footprintVisitSummary, *string, error) {
	if input.Limit == 0 {
		input.Limit = 50
	}
	var cursorAt *time.Time
	cursorID := "00000000-0000-0000-0000-000000000000"
	if input.Cursor != "" {
		rawTime, id, ok := strings.Cut(input.Cursor, "/")
		at, err := time.Parse(time.RFC3339Nano, rawTime)
		if !ok || err != nil || !footprintUUID.MatchString(id) || !at.Before(end) {
			return nil, nil, nil, errors.New("invalid footprint day cursor")
		}
		cursorAt, cursorID = &at, id
	}
	location, err := time.LoadLocation(input.TimeZone)
	if err != nil {
		return nil, nil, nil, errors.New("invalid footprint time zone")
	}
	// Check overlap before applying the cursor. A closed stay on the
	// preceding page can span a later arrival. Open stays have no known end.
	rows, err := db.QueryContext(ctx, `WITH scoped AS (
		SELECT id, captured_at, payload, received_at,
		GREATEST((payload->>'at')::bigint,$4) AS day_arrival,
		CASE WHEN payload->>'end' IS NOT NULL THEN LEAST((payload->>'end')::bigint,$10::bigint) END AS day_departure,
		max((payload->>'end')::bigint) OVER (ORDER BY captured_at,id ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS prior_end
		FROM harness.footprints
		WHERE user_id=$1 AND kind='visit' AND captured_at<$3 AND NOT (payload ? 'deleted')
		AND (captured_at >= $2 OR (payload->>'end')::bigint > $4)
		AND ($9::timestamptz IS NULL OR received_at <= $9)
	), counted AS (
		SELECT *, count(*) OVER () AS records,
			count(*) FILTER (WHERE day_departure IS NULL) OVER () AS unknown_departures,
			COALESCE(sum(day_departure - day_arrival) OVER (),0) AS raw_ms,
			sum(GREATEST(0, day_departure - GREATEST(day_arrival, prior_end))) OVER () AS union_ms,
			max(received_at) OVER () AS latest
		FROM scoped
	)
		SELECT id::text, captured_at, (payload->>'end')::bigint,
		COALESCE(payload->>'city', ''), COALESCE(payload->>'district', ''),
		CASE WHEN $8 THEN COALESCE(payload->>'label', '') ELSE '' END,
		CASE WHEN $8 THEN COALESCE(payload->>'confirmedPurpose', '') ELSE '' END,
		CASE WHEN $8 THEN (payload->>'longitude')::double precision END,
		CASE WHEN $8 THEN (payload->>'latitude')::double precision END,
		CASE WHEN $8 THEN (payload->>'accuracy')::double precision END,
		COALESCE(prior_end > (payload->>'at')::bigint,false), latest,
		records, unknown_departures, trunc(union_ms/1000)::bigint, trunc((raw_ms-union_ms)/1000)::bigint
		FROM counted
		WHERE ($5::timestamptz IS NULL OR (captured_at,id)>($5,$6::uuid))
		ORDER BY captured_at,id LIMIT $7`,
		owner, start, end, start.UnixMilli(), cursorAt, cursorID, input.Limit+1, detailed, input.receivedThrough, end.UnixMilli())
	if err != nil {
		return nil, nil, nil, errors.New("footprint day unavailable")
	}
	defer rows.Close()
	items := make([]footprintDayVisit, 0, input.Limit)
	var lastArrival time.Time
	var lastID string
	stats := &footprintVisitSummary{}
	var nextCursor *string
	for rows.Next() {
		if len(items) == input.Limit {
			cursor := lastArrival.Format(time.RFC3339Nano) + "/" + lastID
			nextCursor = &cursor
			break
		}
		var id string
		var item footprintDayVisit
		var departure sql.NullInt64
		var longitude, latitude sql.NullFloat64
		var received time.Time
		if rows.Scan(&id, &item.Arrival, &departure, &item.City, &item.District, &item.Label, &item.ConfirmedPurpose, &longitude, &latitude, &item.AccuracyMeters, &item.OverlapsPriorVisit, &received,
			&stats.Records, &stats.UnknownDepartures, &stats.UnionSeconds, &stats.OvercountSeconds) != nil {
			return nil, nil, nil, errors.New("footprint day unavailable")
		}
		item.Arrival = item.Arrival.UTC()
		item.TimeQuality = "estimated"
		if longitude.Valid && latitude.Valid {
			item.Coordinates = &[2]float64{longitude.Float64, latitude.Float64}
		}
		item.ArrivalLocal = item.Arrival.In(location)
		item.DepartureStatus = "unknown"
		// Classify only fields the requesting scope can see.
		switch {
		case strings.TrimSpace(item.Label) != "":
			item.PlaceEvidence = "saved_label"
		case strings.TrimSpace(item.City) != "" || strings.TrimSpace(item.District) != "":
			item.PlaceEvidence = "area_only"
		case item.Coordinates != nil:
			item.PlaceEvidence = "coordinates_only"
		default:
			item.PlaceEvidence = "unknown"
		}
		if departure.Valid && departure.Int64 >= item.Arrival.UnixMilli() {
			left := time.UnixMilli(departure.Int64).UTC()
			local := left.In(location)
			item.Departure, item.DepartureLocal = &left, &local
			item.DepartureStatus = "estimated"
			duration := (left.UnixMilli() - item.Arrival.UnixMilli()) / 1000
			dayArrival, dayDeparture := max(start.UnixMilli(), item.Arrival.UnixMilli()), min(end.UnixMilli(), left.UnixMilli())
			dayDuration := (dayDeparture - dayArrival) / 1000
			item.DurationSeconds, item.DurationInDaySeconds = &duration, &dayDuration
		}
		lastID, lastArrival = id, item.Arrival
		receivedUTC := received.UTC()
		stats.latestReceived = &receivedUTC
		items = append(items, item)
	}
	if rows.Err() != nil {
		return nil, nil, nil, errors.New("footprint day unavailable")
	}
	return items, stats, nextCursor, nil
}

func (s *Server) restoreFootprints(c *gin.Context) {
	var cursor int64
	if raw := c.Query("cursor"); raw != "" {
		value, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || value < 0 {
			failJSON(c, http.StatusBadRequest, "invalid history cursor")
			return
		}
		cursor = value
	}
	limit := 50
	if raw := c.Query("limit"); raw != "" {
		value, err := strconv.Atoi(raw)
		if err != nil || value < 1 || value > 100 {
			failJSON(c, http.StatusBadRequest, "invalid history page size")
			return
		}
		limit = value
	}
	db := s.footprintDB(c)
	if db == nil {
		return
	}
	owner, _ := IdentityFrom(c)
	ctx := c.Request.Context()
	tx, err := db.BeginTx(ctx, &sql.TxOptions{Isolation: sql.LevelRepeatableRead, ReadOnly: true})
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "history unavailable")
		return
	}
	defer tx.Rollback()
	clearedThrough, err := footprintRoutesClearedThrough(ctx, tx, owner.ID)
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "history unavailable")
		return
	}
	rows, err := tx.QueryContext(ctx, `SELECT change_id, payload FROM harness.footprints
		WHERE user_id=$1 AND change_id>$2 ORDER BY change_id LIMIT $3`, owner.ID, cursor, limit+1)
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "history unavailable")
		return
	}
	defer rows.Close()
	records := make([]json.RawMessage, 0, limit)
	more := false
	for rows.Next() {
		if len(records) == limit {
			more = true
			break
		}
		var data []byte
		if rows.Scan(&cursor, &data) != nil {
			failJSON(c, http.StatusServiceUnavailable, "history unavailable")
			return
		}
		records = append(records, data)
	}
	if err := rows.Close(); err != nil || rows.Err() != nil || tx.Commit() != nil {
		failJSON(c, http.StatusServiceUnavailable, "history unavailable")
		return
	}
	page := gin.H{"records": records, "next_cursor": strconv.FormatInt(cursor, 10), "has_more": more}
	if clearedThrough > 0 {
		page["routes_cleared_through_ms"] = clearedThrough
	}
	c.JSON(http.StatusOK, page)
}
