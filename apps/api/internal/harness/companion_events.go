package harness

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"net/http"
	"sort"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
)

const (
	companionEventWalkingMinimum = 10 * time.Minute
	companionEventStayMinimum    = 15 * time.Minute
	companionEventDedupeWindow   = 6 * time.Hour
	companionEventDailyBudget    = 3
	companionSignalWindow        = 24 * time.Hour
)

// companionSignal is one coarse observation the device uploads. It never
// carries a raw track: only the stage, the place label and the dwell.
type companionSignal struct {
	ID           string         `json:"id"`
	Kind         string         `json:"kind"`
	PlaceName    string         `json:"place_name"`
	Latitude     float64        `json:"latitude"`
	Longitude    float64        `json:"longitude"`
	StartedAt    time.Time      `json:"started_at"`
	EndedAt      *time.Time     `json:"ended_at,omitempty"`
	DwellSeconds int            `json:"dwell_seconds"`
	Confidence   float64        `json:"confidence"`
	SpeedMPS     float64        `json:"speed_mps"`
	Metadata     map[string]any `json:"metadata,omitempty"`
}

// companionEventContent is everything the traveler would read. It is sealed
// as one blob, so no place name, sentence or payload ever sits in clear text.
type companionEventContent struct {
	Title     string         `json:"title"`
	Body      string         `json:"body"`
	PlaceName string         `json:"place_name"`
	Payload   map[string]any `json:"payload,omitempty"`
}

type companionEvent struct {
	ID        string         `json:"id"`
	Type      string         `json:"type"`
	Title     string         `json:"title"`
	Body      string         `json:"body"`
	PlaceName string         `json:"place_name"`
	CreatedAt time.Time      `json:"created_at"`
	DedupeKey string         `json:"dedupe_key"`
	Payload   map[string]any `json:"payload,omitempty"`
}

func (s *Server) companionEventStore() (*PostgresStore, bool) {
	postgres, ok := s.store.(*PostgresStore)
	if !ok || postgres == nil || postgres.db == nil || s.crypto == nil {
		return nil, false
	}
	return postgres, true
}

// registerCompanionEvents mounts the event endpoints.
func (s *Server) registerCompanionEvents(r *gin.Engine) {
	group := r.Group("/v1/harness/companion-events", s.AuthMiddleware, func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
	})
	group.GET("/capabilities", func(c *gin.Context) {
		_, ok := s.companionEventStore()
		c.JSON(http.StatusOK, gin.H{"available": ok})
	})
	group.Use(func(c *gin.Context) {
		if _, ok := s.companionEventStore(); !ok {
			c.AbortWithStatusJSON(http.StatusServiceUnavailable, gin.H{"error": "companion events unavailable"})
		}
	})
	group.POST("/signals", s.uploadCompanionSignals)
	group.GET("", s.listCompanionEvents)
	group.POST("/:id/ack", s.acknowledgeCompanionEvent)
}

func (s *Server) uploadCompanionSignals(c *gin.Context) {
	postgres, _ := s.companionEventStore()
	ident, _ := IdentityFrom(c)
	var input struct {
		Signals []companionSignal `json:"signals"`
	}
	if decodeStrict(c, &input, maxBodyJSON) != nil || len(input.Signals) == 0 || len(input.Signals) > 50 {
		failJSON(c, http.StatusBadRequest, "invalid signals")
		return
	}
	now := s.now().UTC()
	// The device drops a rejected batch, so nothing is written until the whole
	// batch is known to be valid. A partial write would silently lose the rest.
	type sealedSignal struct {
		signal companionSignal
		sealed []byte
	}
	prepared := make([]sealedSignal, 0, len(input.Signals))
	for _, signal := range input.Signals {
		if !briefUUID.MatchString(signal.ID) || signal.StartedAt.IsZero() {
			failJSON(c, http.StatusBadRequest, "invalid signals")
			return
		}
		switch signal.Kind {
		case "walking", "staying", "arrival", "departure":
		default:
			failJSON(c, http.StatusBadRequest, "invalid signals")
			return
		}
		if signal.DwellSeconds < 0 || signal.DwellSeconds > 86400 {
			failJSON(c, http.StatusBadRequest, "invalid signals")
			return
		}
		payload, err := json.Marshal(signal)
		if err != nil {
			failJSON(c, http.StatusBadRequest, "invalid signals")
			return
		}
		sealed, err := s.crypto.Seal(TokenAAD(ident.ID, "companion-signal/"+signal.ID), payload)
		if err != nil {
			failJSON(c, http.StatusServiceUnavailable, "companion events unavailable")
			return
		}
		prepared = append(prepared, sealedSignal{signal: signal, sealed: sealed})
	}
	accepted := 0
	for _, item := range prepared {
		signal := item.signal
		result, err := postgres.db.ExecContext(c.Request.Context(), `INSERT INTO harness.companion_signals
			(owner_id, id, kind, payload_enc, started_at, ended_at, dwell_seconds, created_at)
			VALUES ($1,$2,$3,$4,$5,$6,$7,$8)
			ON CONFLICT (owner_id, id) DO NOTHING`,
			ident.ID, signal.ID, signal.Kind, item.sealed,
			signal.StartedAt.UTC(), signal.EndedAt, signal.DwellSeconds, now)
		if err != nil {
			failJSON(c, http.StatusServiceUnavailable, "companion events unavailable")
			return
		}
		if affected, err := result.RowsAffected(); err == nil && affected == 1 {
			accepted++
		}
	}
	if err := s.detectCompanionEvents(c.Request.Context(), ident.ID, now); err != nil {
		failJSON(c, http.StatusServiceUnavailable, "companion events unavailable")
		return
	}
	c.JSON(http.StatusOK, gin.H{"accepted": accepted})
}

func (s *Server) listCompanionEvents(c *gin.Context) {
	postgres, _ := s.companionEventStore()
	ident, _ := IdentityFrom(c)
	since := time.Time{}
	if raw := strings.TrimSpace(c.Query("since")); raw != "" {
		parsed, err := time.Parse(time.RFC3339, raw)
		if err != nil {
			failJSON(c, http.StatusBadRequest, "invalid since")
			return
		}
		since = parsed.UTC()
	}
	limit := 50
	if raw := strings.TrimSpace(c.Query("limit")); raw != "" {
		var parsed int
		if _, err := fmt.Sscanf(raw, "%d", &parsed); err != nil || parsed <= 0 || parsed > 200 {
			failJSON(c, http.StatusBadRequest, "invalid limit")
			return
		}
		limit = parsed
	}
	rows, err := postgres.db.QueryContext(c.Request.Context(), `SELECT id::text, type, content_enc,
		created_at, dedupe_key FROM harness.companion_events
		WHERE owner_id=$1 AND acknowledged_at IS NULL AND created_at>$2
		ORDER BY created_at DESC LIMIT $3`, ident.ID, since, limit)
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "companion events unavailable")
		return
	}
	defer rows.Close()
	events := []companionEvent{}
	// The cursor is the newest row this page saw, so the device never has to
	// trust its own clock: an event created while the page was in flight has a
	// later timestamp and is picked up next time.
	newest := since
	for rows.Next() {
		var event companionEvent
		var sealed []byte
		if err := rows.Scan(&event.ID, &event.Type, &sealed, &event.CreatedAt, &event.DedupeKey); err != nil {
			failJSON(c, http.StatusServiceUnavailable, "companion events unavailable")
			return
		}
		if event.CreatedAt.After(newest) {
			newest = event.CreatedAt
		}
		// A row that cannot be opened belongs to another key or was tampered
		// with. It is never shown, and it never fails the whole feed.
		plain, err := s.crypto.Open(TokenAAD(ident.ID, "companion-event/"+event.ID), sealed)
		if err != nil {
			continue
		}
		var content companionEventContent
		if json.Unmarshal(plain, &content) != nil {
			continue
		}
		event.Title, event.Body = content.Title, content.Body
		event.PlaceName, event.Payload = content.PlaceName, content.Payload
		events = append(events, event)
	}
	if err := rows.Err(); err != nil {
		failJSON(c, http.StatusServiceUnavailable, "companion events unavailable")
		return
	}
	c.JSON(http.StatusOK, gin.H{"events": events, "cursor": newest.UTC().Format(time.RFC3339Nano)})
}

func (s *Server) acknowledgeCompanionEvent(c *gin.Context) {
	postgres, _ := s.companionEventStore()
	ident, _ := IdentityFrom(c)
	id := c.Param("id")
	if !briefUUID.MatchString(id) {
		failJSON(c, http.StatusBadRequest, "invalid event identity")
		return
	}
	result, err := postgres.db.ExecContext(c.Request.Context(), `UPDATE harness.companion_events
		SET acknowledged_at=$3 WHERE owner_id=$1 AND id=$2 AND acknowledged_at IS NULL`,
		ident.ID, id, s.now().UTC())
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "companion events unavailable")
		return
	}
	affected, _ := result.RowsAffected()
	c.JSON(http.StatusOK, gin.H{"acknowledged": affected == 1})
}

// RunCompanionEvents re-evaluates open signals on a slow tick so a stay that
// is still going becomes an event without waiting for the device to report it.
func (s *Server) RunCompanionEvents(ctx context.Context) {
	if _, ok := s.companionEventStore(); !ok {
		return
	}
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
		postgres, _ := s.companionEventStore()
		now := s.now().UTC()
		rows, err := postgres.db.QueryContext(ctx, `SELECT DISTINCT owner_id FROM harness.companion_signals
			WHERE started_at>$1`, now.Add(-companionSignalWindow))
		if err != nil {
			continue
		}
		owners := []string{}
		for rows.Next() {
			var owner string
			if err := rows.Scan(&owner); err == nil {
				owners = append(owners, owner)
			}
		}
		rows.Close()
		for _, owner := range owners {
			_ = s.detectCompanionEvents(ctx, owner, now)
		}
	}
}

type companionStoredSignal struct {
	kind      string
	placeName string
	startedAt time.Time
	endedAt   *time.Time
	dwell     int
	timezone  string
}

// detectCompanionEvents turns recent signals into at most a few events per
// day. The rules are deterministic: no model call decides whether an event
// exists, so the same signals always produce the same events.
func (s *Server) detectCompanionEvents(ctx context.Context, owner string, now time.Time) error {
	postgres, _ := s.companionEventStore()
	rows, err := postgres.db.QueryContext(ctx, `SELECT id::text, kind, started_at, ended_at, dwell_seconds, payload_enc
		FROM harness.companion_signals WHERE owner_id=$1 AND started_at>$2
		ORDER BY started_at`, owner, now.Add(-companionSignalWindow))
	if err != nil {
		return err
	}
	signals := []companionStoredSignal{}
	for rows.Next() {
		var stored companionStoredSignal
		var id string
		var sealed []byte
		if err := rows.Scan(&id, &stored.kind, &stored.startedAt, &stored.endedAt, &stored.dwell, &sealed); err != nil {
			rows.Close()
			return err
		}
		if len(sealed) != 0 {
			if plain, err := s.crypto.Open(TokenAAD(owner, "companion-signal/"+id), sealed); err == nil {
				var signal companionSignal
				if json.Unmarshal(plain, &signal) == nil {
					stored.placeName = strings.TrimSpace(signal.PlaceName)
					if zone, ok := signal.Metadata["timezone"].(string); ok {
						stored.timezone = zone
					}
				}
			}
		}
		signals = append(signals, stored)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}

	if len(signals) == 0 {
		return nil
	}
	// The newest signal that carries a zone decides quiet hours and the local
	// day the daily budget follows.
	zone := ""
	for _, signal := range signals {
		if signal.timezone != "" {
			zone = signal.timezone
		}
	}
	var budget int
	if err := postgres.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM harness.companion_events
		WHERE owner_id=$1 AND created_at>$2`, owner, localDayStart(zone, now)).Scan(&budget); err != nil {
		return err
	}
	if budget >= companionEventDailyBudget {
		return nil
	}

	bucket := now.Unix() / int64(companionEventDedupeWindow.Seconds())
	walks := []companionInterval{}
	bestStay := companionStoredSignal{}
	bestStaySeconds := 0
	for _, signal := range signals {
		switch signal.kind {
		case "walking":
			start := signal.startedAt.UTC()
			end := now
			if signal.endedAt != nil {
				end = signal.endedAt.UTC()
			}
			if end.After(start) {
				walks = append(walks, companionInterval{start: start, end: end})
			}
		case "staying":
			seconds := signal.dwell
			if seconds <= 0 {
				seconds = signalDuration(signal, now)
			}
			if signal.placeName != "" && seconds > bestStaySeconds {
				bestStay, bestStaySeconds = signal, seconds
			}
		}
	}
	walkingSeconds := mergedSeconds(walks)
	quiet := quietHours(zone, now)
	if bestStaySeconds >= int(companionEventStayMinimum.Seconds()) && !quiet {
		minutes := bestStaySeconds / 60
		inserted, err := s.insertCompanionEvent(ctx, owner, now, "stay",
			"在 "+bestStay.placeName+" 待了一会儿",
			fmt.Sprintf("你在 %s 已经待了 %d 分钟。要不要看看附近还有什么值得走过去的？", bestStay.placeName, minutes),
			bestStay.placeName, fmt.Sprintf("stay:%s:%d", bestStay.placeName, bucket),
			map[string]any{"dwell_seconds": bestStaySeconds})
		if err != nil {
			return err
		}
		if inserted {
			budget++
		}
	}
	if walkingSeconds >= int(companionEventWalkingMinimum.Seconds()) && budget < companionEventDailyBudget && !quiet {
		minutes := walkingSeconds / 60
		if _, err := s.insertCompanionEvent(ctx, owner, now, "walking",
			"散步中",
			fmt.Sprintf("你已经走了 %d 分钟。附近有几家值得停一下的地方，要看看吗？", minutes),
			"", fmt.Sprintf("walking:%d", bucket),
			map[string]any{"walking_seconds": walkingSeconds}); err != nil {
			return err
		}
	}
	return nil
}

// insertCompanionEvent stores one event. The readable content is sealed under
// the row identity, and the natural dedupe key is blinded, so neither the
// sentence nor the place it names is readable in the table.
func (s *Server) insertCompanionEvent(ctx context.Context, owner string, now time.Time, kind, title, body, place, naturalKey string, payload map[string]any) (bool, error) {
	postgres, _ := s.companionEventStore()
	id, err := newCompanionEventID()
	if err != nil {
		return false, err
	}
	raw, err := json.Marshal(companionEventContent{Title: title, Body: body, PlaceName: place, Payload: payload})
	if err != nil {
		return false, err
	}
	sealed, err := s.crypto.Seal(TokenAAD(owner, "companion-event/"+id), raw)
	if err != nil {
		return false, err
	}
	dedupe, err := s.crypto.Blind("companion-event", []byte(owner+"|"+naturalKey))
	if err != nil {
		return false, err
	}
	result, err := postgres.db.ExecContext(ctx, `INSERT INTO harness.companion_events
		(owner_id, id, type, content_enc, dedupe_key, created_at)
		VALUES ($1, $2, $3, $4, $5, $6)
		ON CONFLICT (owner_id, dedupe_key) DO NOTHING`,
		owner, id, kind, sealed, dedupe, now)
	if err != nil {
		return false, err
	}
	// A dedupe conflict is not a new event, so it must not spend budget.
	affected, err := result.RowsAffected()
	return err == nil && affected == 1, nil
}

// newCompanionEventID returns a random UUID v4. The identity has to exist
// before sealing, because the ciphertext is bound to it.
func newCompanionEventID() (string, error) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	raw[6] = (raw[6] & 0x0f) | 0x40
	raw[8] = (raw[8] & 0x3f) | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", raw[0:4], raw[4:6], raw[6:8], raw[8:10], raw[10:16]), nil
}

// companionInterval is one stretch of movement.
type companionInterval struct {
	start time.Time
	end   time.Time
}

// mergedSeconds returns the length of the union of the intervals. The device
// re-reports a running segment every few minutes with the same start, so
// summing the raw durations would count one walk many times.
func mergedSeconds(intervals []companionInterval) int {
	if len(intervals) == 0 {
		return 0
	}
	sort.Slice(intervals, func(i, j int) bool { return intervals[i].start.Before(intervals[j].start) })
	total := 0
	current := intervals[0]
	for _, next := range intervals[1:] {
		if !next.start.After(current.end) {
			if next.end.After(current.end) {
				current.end = next.end
			}
			continue
		}
		total += int(current.end.Sub(current.start).Seconds())
		current = next
	}
	total += int(current.end.Sub(current.start).Seconds())
	if total < 0 {
		return 0
	}
	if total > 86400 {
		return 86400
	}
	return total
}

// localDayStart returns the start of the traveler's current local day, so the
// daily budget follows their calendar instead of a rolling window.
func localDayStart(zone string, now time.Time) time.Time {
	location := time.UTC
	if zone != "" {
		if parsed, err := time.LoadLocation(zone); err == nil {
			location = parsed
		}
	}
	local := now.In(location)
	return time.Date(local.Year(), local.Month(), local.Day(), 0, 0, 0, 0, location).UTC()
}

func signalDuration(signal companionStoredSignal, now time.Time) int {
	end := now
	if signal.endedAt != nil {
		end = signal.endedAt.UTC()
	}
	seconds := int(end.Sub(signal.startedAt.UTC()).Seconds())
	if seconds < 0 {
		return 0
	}
	if seconds > 86400 {
		return 86400
	}
	return seconds
}

// quietHours suppresses events between 23:00 and 08:00 in the traveler's own
// time zone. An unknown zone falls back to UTC.
func quietHours(zone string, now time.Time) bool {
	location := time.UTC
	if zone != "" {
		if parsed, err := time.LoadLocation(zone); err == nil {
			location = parsed
		}
	}
	hour := now.In(location).Hour()
	return hour >= 23 || hour < 8
}
