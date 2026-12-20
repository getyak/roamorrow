package harness

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"math"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
)

// errCompanionReminderExists reports a follow-up that is already stored. The
// server never overwrites it in place.
var errCompanionReminderExists = errors.New("companion reminder already exists")

// errCompanionAccountDeleting reports that the owner asked for the account
// to be deleted. A companion write must never recreate the rows the deletion
// request removed.
var errCompanionAccountDeleting = errors.New("account deletion requested")

// companionWriteAllowed reports whether the owner may still write companion
// data. A pending deletion request closes the write path: the rows it
// removed must not come back.
func companionWriteAllowed(ctx context.Context, query companionQueryRow, owner string) error {
	var deleting bool
	if err := query.QueryRowContext(ctx, `SELECT EXISTS (
		SELECT 1 FROM harness.account_deletion_requests WHERE user_id=$1)`, owner).Scan(&deleting); err != nil {
		return err
	}
	if deleting {
		return errCompanionAccountDeleting
	}
	return nil
}

type companionQueryRow interface {
	QueryRowContext(context.Context, string, ...any) *sql.Row
}

func lockCompanionWrite(ctx context.Context, tx *sql.Tx, owner string) error {
	if _, err := lockOwnerGeneration(ctx, tx, owner); err != nil {
		return err
	}
	return companionWriteAllowed(ctx, tx, owner)
}

func beginCompanionWrite(ctx context.Context, store *PostgresStore, owner string) (*sql.Tx, error) {
	tx, err := store.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	if err := lockCompanionWrite(ctx, tx, owner); err != nil {
		_ = tx.Rollback()
		return nil, err
	}
	return tx, nil
}

const (
	companionDataMaxBody   = 512 * 1024
	companionDataMaxNotes  = 200
	companionDataMaxRoutes = 100
	companionDataMaxTags   = 16
	companionDataMaxTagLen = 64
	companionDataMaxID     = 160
	companionDataMaxText   = 8000
	companionDataMaxTitle  = 300
	companionDataMaxLegs   = 200
	companionDataMaxPlace  = 200
	companionDataMaxSum    = 4000
	companionDataMaxList   = 100
	companionDataPageSize  = 50
)

// companionRoutePlace is one end of a stored route.
type companionRoutePlace struct {
	Name      string  `json:"name"`
	Latitude  float64 `json:"latitude"`
	Longitude float64 `json:"longitude"`
}

// companionRouteLeg is one leg of a stored route.
type companionRouteLeg struct {
	From      string  `json:"from"`
	To        string  `json:"to"`
	DistanceM float64 `json:"distance_m"`
	DurationS float64 `json:"duration_s"`
	Mode      string  `json:"mode"`
}

// companionRoute is the encrypted route payload. The whole record travels
// through one AES-GCM envelope so a route is never stored in clear.
type companionRoute struct {
	ID          string               `json:"id"`
	Title       string               `json:"title"`
	StartedAt   time.Time            `json:"started_at"`
	EndedAt     *time.Time           `json:"ended_at,omitempty"`
	Mode        string               `json:"mode"`
	DistanceM   float64              `json:"distance_m"`
	DurationS   float64              `json:"duration_s"`
	Origin      *companionRoutePlace `json:"origin,omitempty"`
	Destination *companionRoutePlace `json:"destination,omitempty"`
	Legs        []companionRouteLeg  `json:"legs,omitempty"`
	Summary     string               `json:"summary,omitempty"`
}

// companionNote is one device-owned note. The text is encrypted; the tags and
// the timestamps stay in clear so the device can sync incrementally.
type companionNote struct {
	ID        string    `json:"id"`
	Text      string    `json:"text"`
	CreatedAt time.Time `json:"created_at"`
	UpdatedAt time.Time `json:"updated_at"`
	Tags      []string  `json:"tags"`
}

// companionNotePayload is the sealed content of one note. The instants the
// device reported travel inside the ciphertext: the row itself carries the
// server clock, so a device clock that runs ahead can never hide a note from
// every later sync.
type companionNotePayload struct {
	Text      string    `json:"text"`
	CreatedAt time.Time `json:"created_at"`
	UpdatedAt time.Time `json:"updated_at"`
}

// companionNoteView is the note the device reads back. The updated_at is the
// server clock the device syncs on; the instants the device reported travel
// next to it.
type companionNoteView struct {
	ID              string    `json:"id"`
	Text            string    `json:"text"`
	CreatedAt       time.Time `json:"created_at"`
	UpdatedAt       time.Time `json:"updated_at"`
	Tags            []string  `json:"tags"`
	ClientCreatedAt time.Time `json:"client_created_at"`
	ClientUpdatedAt time.Time `json:"client_updated_at"`
}

// sealCompanionNote encrypts the text and the instants of one note.
func (s *Server) sealCompanionNote(owner string, note companionNote) ([]byte, error) {
	raw, err := json.Marshal(companionNotePayload{
		Text:      note.Text,
		CreatedAt: note.CreatedAt.UTC(),
		UpdatedAt: note.UpdatedAt.UTC(),
	})
	if err != nil {
		return nil, err
	}
	return s.crypto.Seal(companionNoteAAD(owner, note.ID), raw)
}

// openCompanionNote decrypts one note. A row that cannot be opened belongs to
// another key or was tampered with.
func (s *Server) openCompanionNote(owner, id string, sealed []byte) (companionNotePayload, error) {
	var payload companionNotePayload
	plain, err := s.crypto.Open(companionNoteAAD(owner, id), sealed)
	if err != nil {
		return payload, err
	}
	if err := json.Unmarshal(plain, &payload); err != nil {
		return payload, err
	}
	return payload, nil
}

// companionReminder is one stored follow-up. Title and note are encrypted;
// the status and the due timestamp stay in clear so reminders can be listed
// and filtered without opening the ciphertext.
type companionReminder struct {
	ID        string     `json:"id"`
	Title     string     `json:"title"`
	Note      string     `json:"note"`
	DueAt     *time.Time `json:"due_at"`
	Status    string     `json:"status"`
	CreatedAt time.Time  `json:"created_at"`
}

// companionNoteAAD binds an encrypted note to its owner and record id.
func companionNoteAAD(owner, id string) []byte {
	return TokenAAD(owner, "companion-note/"+id+"/text")
}

// companionRouteAAD binds an encrypted route to its owner and record id.
func companionRouteAAD(owner, id string) []byte {
	return TokenAAD(owner, "companion-route/"+id)
}

// companionReminderTitleAAD binds an encrypted reminder title to its owner.
func companionReminderTitleAAD(owner, id string) []byte {
	return TokenAAD(owner, "companion-reminder/"+id+"/title")
}

// companionReminderNoteAAD binds an encrypted reminder note to its owner.
func companionReminderNoteAAD(owner, id string) []byte {
	return TokenAAD(owner, "companion-reminder/"+id+"/note")
}

// companionDataStore returns the private store used by the companion data
// endpoints and by the companion tools. Both need the AES-GCM cipher; without
// it the content would have to be stored in clear, so the feature stays off.
func (s *Server) companionDataStore() (*PostgresStore, bool) {
	store, ok := s.store.(*PostgresStore)
	if !ok || store == nil || store.db == nil || s.crypto == nil {
		return nil, false
	}
	return store, true
}

// registerCompanionData mounts the device-to-server data endpoints. Every
// response is owner-scoped and never cached.
func (s *Server) registerCompanionData(r *gin.Engine) {
	group := r.Group("/v1/harness/companion-data", s.AuthMiddleware, func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
	})
	group.GET("/capabilities", func(c *gin.Context) {
		_, ok := s.companionDataStore()
		c.JSON(http.StatusOK, gin.H{"available": ok})
	})
	group.POST("/notes", s.upsertCompanionNotes)
	group.GET("/notes", s.listCompanionNotes)
	group.POST("/routes", s.upsertCompanionRoutes)
	group.GET("/routes", s.listCompanionRoutes)
	group.GET("/reminders", s.listCompanionReminders)
}

// newCompanionRecordID returns an unguessable identifier for a server-created
// companion record.
func newCompanionRecordID() (string, error) {
	buf := make([]byte, 16)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}

// validCompanionRecordID keeps identifiers printable and bounded so they can
// never smuggle control characters or unbounded payloads.
func validCompanionRecordID(id string) bool {
	if id == "" || len(id) > companionDataMaxID || strings.IndexByte(id, 0) >= 0 {
		return false
	}
	for _, r := range id {
		if r < 0x20 || r == 0x7f {
			return false
		}
	}
	return true
}

func validCompanionText(value string, limit int) bool {
	return len([]rune(value)) <= limit && strings.IndexByte(value, 0) < 0
}

// validCompanionTimestamp keeps stored instants inside a sane range.
func validCompanionTimestamp(value time.Time) bool {
	return value.Year() >= 1970 && value.Year() <= 2200
}

func validCompanionCoordinate(latitude, longitude float64) bool {
	if math.IsNaN(latitude) || math.IsNaN(longitude) || math.IsInf(latitude, 0) || math.IsInf(longitude, 0) {
		return false
	}
	return math.Abs(latitude) <= 90 && math.Abs(longitude) <= 180
}

// normalizeCompanionNote validates one incoming note.
func normalizeCompanionNote(note companionNote, now time.Time) (companionNote, bool) {
	note.ID = strings.TrimSpace(note.ID)
	if !validCompanionRecordID(note.ID) {
		return note, false
	}
	if !validCompanionText(note.Text, companionDataMaxText) || strings.TrimSpace(note.Text) == "" {
		return note, false
	}
	tags := make([]string, 0, len(note.Tags))
	if len(note.Tags) > companionDataMaxTags {
		return note, false
	}
	for _, tag := range note.Tags {
		tag = strings.TrimSpace(tag)
		if tag == "" || len([]rune(tag)) > companionDataMaxTagLen || strings.IndexByte(tag, 0) >= 0 {
			return note, false
		}
		tags = append(tags, tag)
	}
	note.Tags = tags
	if note.CreatedAt.IsZero() {
		note.CreatedAt = now
	}
	if note.UpdatedAt.IsZero() {
		note.UpdatedAt = now
	}
	if !validCompanionTimestamp(note.CreatedAt) || !validCompanionTimestamp(note.UpdatedAt) {
		return note, false
	}
	return note, true
}

// normalizeCompanionRoute validates one incoming route.
func normalizeCompanionRoute(route companionRoute, now time.Time) (companionRoute, bool) {
	route.ID = strings.TrimSpace(route.ID)
	if !validCompanionRecordID(route.ID) {
		return route, false
	}
	if !validCompanionText(route.Title, companionDataMaxTitle) {
		return route, false
	}
	if !validCompanionText(route.Mode, companionDataMaxPlace) {
		return route, false
	}
	if !validCompanionText(route.Summary, companionDataMaxSum) {
		return route, false
	}
	if route.StartedAt.IsZero() {
		route.StartedAt = now
	}
	if !validCompanionTimestamp(route.StartedAt) {
		return route, false
	}
	if route.EndedAt != nil && (route.EndedAt.Before(route.StartedAt) || !validCompanionTimestamp(*route.EndedAt)) {
		return route, false
	}
	for _, place := range []*companionRoutePlace{route.Origin, route.Destination} {
		if place == nil {
			continue
		}
		if !validCompanionText(place.Name, companionDataMaxPlace) {
			return route, false
		}
		if !validCompanionCoordinate(place.Latitude, place.Longitude) {
			return route, false
		}
	}
	if len(route.Legs) > companionDataMaxLegs {
		return route, false
	}
	for _, leg := range route.Legs {
		if !validCompanionText(leg.From, companionDataMaxPlace) || !validCompanionText(leg.To, companionDataMaxPlace) ||
			!validCompanionText(leg.Mode, companionDataMaxPlace) {
			return route, false
		}
		if math.IsNaN(leg.DistanceM) || math.IsNaN(leg.DurationS) ||
			math.IsInf(leg.DistanceM, 0) || math.IsInf(leg.DurationS, 0) {
			return route, false
		}
	}
	return route, true
}

// upsertCompanionNotes stores device notes by owner and id. Re-sending the
// same id replaces its content.
func (s *Server) upsertCompanionNotes(c *gin.Context) {
	store, ok := s.companionDataStore()
	if !ok {
		failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
		return
	}
	var body struct {
		Notes []companionNote `json:"notes"`
	}
	if decodeStrict(c, &body, companionDataMaxBody) != nil ||
		len(body.Notes) == 0 || len(body.Notes) > companionDataMaxNotes {
		failJSON(c, http.StatusBadRequest, "invalid notes request")
		return
	}
	ident, _ := IdentityFrom(c)
	owner := ident.ID
	now := s.now().UTC()
	tx, err := beginCompanionWrite(c.Request.Context(), store, owner)
	if err != nil {
		if errors.Is(err, errCompanionAccountDeleting) {
			failJSON(c, http.StatusGone, "account deletion requested")
			return
		}
		failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
		return
	}
	defer tx.Rollback()
	stored := make([]companionNoteView, 0, len(body.Notes))
	for _, note := range body.Notes {
		clean, valid := normalizeCompanionNote(note, now)
		if !valid {
			failJSON(c, http.StatusBadRequest, "invalid note")
			return
		}
		sealed, err := s.sealCompanionNote(owner, clean)
		if err != nil {
			failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
			return
		}
		tags, err := json.Marshal(clean.Tags)
		if err != nil {
			failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
			return
		}
		// The row carries the server clock for the update: a device clock
		// that runs ahead would otherwise hide the note from every later
		// sync. The instants the device reported stay in the sealed
		// payload.
		if _, err := tx.ExecContext(c.Request.Context(), `INSERT INTO harness.companion_notes
			(owner_id,id,text_enc,tags,created_at,updated_at) VALUES ($1,$2,$3,$4,$5,$6)
			ON CONFLICT (owner_id,id) DO UPDATE SET text_enc=EXCLUDED.text_enc,
				tags=EXCLUDED.tags, updated_at=EXCLUDED.updated_at`,
			owner, clean.ID, sealed, string(tags), clean.CreatedAt, now); err != nil {
			failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
			return
		}
		stored = append(stored, companionNoteView{
			ID:              clean.ID,
			Text:            clean.Text,
			CreatedAt:       clean.CreatedAt.UTC(),
			UpdatedAt:       now,
			Tags:            clean.Tags,
			ClientCreatedAt: clean.CreatedAt.UTC(),
			ClientUpdatedAt: clean.UpdatedAt.UTC(),
		})
	}
	if err := tx.Commit(); err != nil {
		failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
		return
	}
	c.JSON(http.StatusOK, gin.H{"notes": stored})
}

// listCompanionNotes returns the caller notes, optionally only the ones
// changed after the given instant.
func (s *Server) listCompanionNotes(c *gin.Context) {
	store, ok := s.companionDataStore()
	if !ok {
		failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
		return
	}
	var since *time.Time
	if raw := strings.TrimSpace(c.Query("since")); raw != "" {
		parsed, err := time.Parse(time.RFC3339, raw)
		if err != nil {
			failJSON(c, http.StatusBadRequest, "invalid since")
			return
		}
		utc := parsed.UTC()
		since = &utc
	}
	ident, _ := IdentityFrom(c)
	owner := ident.ID
	rows, err := store.db.QueryContext(c.Request.Context(), `SELECT id, text_enc, tags, created_at, updated_at
		FROM harness.companion_notes
		WHERE owner_id=$1 AND ($2::timestamptz IS NULL OR updated_at > $2)
		ORDER BY updated_at DESC, id LIMIT $3`, owner, since, companionDataMaxList)
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
		return
	}
	defer rows.Close()
	notes := make([]companionNoteView, 0)
	for rows.Next() {
		var note companionNoteView
		var sealed, tags []byte
		if err := rows.Scan(&note.ID, &sealed, &tags, &note.CreatedAt, &note.UpdatedAt); err != nil {
			failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
			return
		}
		payload, err := s.openCompanionNote(owner, note.ID, sealed)
		if err != nil {
			// A row that cannot be opened belongs to another key, was
			// tampered with, or was written by an older payload format. It
			// is skipped instead of failing the whole list and hiding every
			// readable note with it.
			continue
		}
		note.Text = payload.Text
		note.Tags = []string{}
		if len(tags) > 0 && json.Unmarshal(tags, &note.Tags) != nil {
			note.Tags = []string{}
		}
		note.CreatedAt = note.CreatedAt.UTC()
		note.UpdatedAt = note.UpdatedAt.UTC()
		note.ClientCreatedAt = payload.CreatedAt.UTC()
		note.ClientUpdatedAt = payload.UpdatedAt.UTC()
		notes = append(notes, note)
	}
	if err := rows.Err(); err != nil {
		failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
		return
	}
	c.JSON(http.StatusOK, gin.H{"notes": notes})
}

// upsertCompanionRoutes stores device routes by owner and id. The whole route
// is stored as one encrypted JSON payload.
func (s *Server) upsertCompanionRoutes(c *gin.Context) {
	store, ok := s.companionDataStore()
	if !ok {
		failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
		return
	}
	var body struct {
		Routes []companionRoute `json:"routes"`
	}
	if decodeStrict(c, &body, companionDataMaxBody) != nil ||
		len(body.Routes) == 0 || len(body.Routes) > companionDataMaxRoutes {
		failJSON(c, http.StatusBadRequest, "invalid routes request")
		return
	}
	ident, _ := IdentityFrom(c)
	owner := ident.ID
	now := s.now().UTC()
	tx, err := beginCompanionWrite(c.Request.Context(), store, owner)
	if err != nil {
		if errors.Is(err, errCompanionAccountDeleting) {
			failJSON(c, http.StatusGone, "account deletion requested")
			return
		}
		failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
		return
	}
	defer tx.Rollback()
	stored := make([]companionRoute, 0, len(body.Routes))
	for _, route := range body.Routes {
		clean, valid := normalizeCompanionRoute(route, now)
		if !valid {
			failJSON(c, http.StatusBadRequest, "invalid route")
			return
		}
		if err := s.storeCompanionRoute(c.Request.Context(), tx, owner, clean, now); err != nil {
			failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
			return
		}
		stored = append(stored, clean)
	}
	if err := tx.Commit(); err != nil {
		failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
		return
	}
	c.JSON(http.StatusOK, gin.H{"routes": stored})
}

// storeCompanionRoute encrypts and upserts one route.
func (s *Server) storeCompanionRoute(ctx context.Context, tx *sql.Tx, owner string,
	route companionRoute, now time.Time) error {
	payload, err := json.Marshal(route)
	if err != nil {
		return err
	}
	sealed, err := s.crypto.Seal(companionRouteAAD(owner, route.ID), payload)
	if err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx, `INSERT INTO harness.companion_routes
		(owner_id,id,payload_enc,started_at,updated_at) VALUES ($1,$2,$3,$4,$5)
		ON CONFLICT (owner_id,id) DO UPDATE SET payload_enc=EXCLUDED.payload_enc,
			started_at=EXCLUDED.started_at, updated_at=EXCLUDED.updated_at`,
		owner, route.ID, sealed, route.StartedAt, now)
	return err
}

// listCompanionRoutes returns the most recent stored routes.
func (s *Server) listCompanionRoutes(c *gin.Context) {
	store, ok := s.companionDataStore()
	if !ok {
		failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
		return
	}
	limit := companionDataPageSize
	if raw := strings.TrimSpace(c.Query("limit")); raw != "" {
		value, err := strconv.Atoi(raw)
		if err != nil || value < 1 || value > companionDataMaxList {
			failJSON(c, http.StatusBadRequest, "invalid limit")
			return
		}
		limit = value
	}
	ident, _ := IdentityFrom(c)
	routes, err := s.readCompanionRoutes(c.Request.Context(), store, ident.ID, limit, nil, 0)
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
		return
	}
	c.JSON(http.StatusOK, gin.H{"routes": routes})
}

// listCompanionReminders returns the caller stored follow-ups.
func (s *Server) listCompanionReminders(c *gin.Context) {
	store, ok := s.companionDataStore()
	if !ok {
		failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
		return
	}
	limit := companionDataPageSize
	if raw := strings.TrimSpace(c.Query("limit")); raw != "" {
		value, err := strconv.Atoi(raw)
		if err != nil || value < 1 || value > companionDataMaxList {
			failJSON(c, http.StatusBadRequest, "invalid limit")
			return
		}
		limit = value
	}
	ident, _ := IdentityFrom(c)
	reminders, err := s.readCompanionReminders(c.Request.Context(), store, ident.ID, limit)
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "companion data unavailable")
		return
	}
	c.JSON(http.StatusOK, gin.H{"reminders": reminders})
}

// readCompanionRoutes decrypts the stored routes of one owner, newest first.
func (s *Server) readCompanionRoutes(ctx context.Context, store *PostgresStore, owner string,
	limit int, since *time.Time, offset int) ([]companionRoute, error) {
	if limit <= 0 || limit > companionDataMaxList {
		limit = companionDataPageSize
	}
	rows, err := store.db.QueryContext(ctx, `SELECT id, payload_enc FROM harness.companion_routes
		WHERE owner_id=$1 AND ($2::timestamptz IS NULL OR started_at >= $2)
		ORDER BY started_at DESC, id LIMIT $3 OFFSET $4`, owner, since, limit, offset)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	routes := make([]companionRoute, 0)
	for rows.Next() {
		var id string
		var sealed []byte
		if err := rows.Scan(&id, &sealed); err != nil {
			return nil, err
		}
		plain, err := s.crypto.Open(companionRouteAAD(owner, id), sealed)
		if err != nil {
			return nil, err
		}
		var route companionRoute
		if err := json.Unmarshal(plain, &route); err != nil {
			return nil, err
		}
		routes = append(routes, route)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return routes, nil
}

// readCompanionReminders decrypts the stored follow-ups of one owner.
func (s *Server) readCompanionReminders(ctx context.Context, store *PostgresStore, owner string,
	limit int) ([]companionReminder, error) {
	if limit <= 0 || limit > companionDataMaxList {
		limit = companionDataPageSize
	}
	rows, err := store.db.QueryContext(ctx, `SELECT id, title_enc, note_enc, due_at, status, created_at
		FROM harness.companion_reminders WHERE owner_id=$1
		ORDER BY COALESCE(due_at, created_at) ASC, id LIMIT $2`, owner, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	reminders := make([]companionReminder, 0)
	for rows.Next() {
		var reminder companionReminder
		var title, note []byte
		var due sql.NullTime
		if err := rows.Scan(&reminder.ID, &title, &note, &due, &reminder.Status, &reminder.CreatedAt); err != nil {
			return nil, err
		}
		plainTitle, err := s.crypto.Open(companionReminderTitleAAD(owner, reminder.ID), title)
		if err != nil {
			return nil, err
		}
		reminder.Title = string(plainTitle)
		if len(note) > 0 {
			plainNote, err := s.crypto.Open(companionReminderNoteAAD(owner, reminder.ID), note)
			if err != nil {
				return nil, err
			}
			reminder.Note = string(plainNote)
		}
		if due.Valid {
			value := due.Time.UTC()
			reminder.DueAt = &value
		}
		reminder.CreatedAt = reminder.CreatedAt.UTC()
		reminders = append(reminders, reminder)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return reminders, nil
}

// writeCompanionReminder stores or replaces one follow-up.
func (s *Server) writeCompanionReminder(ctx context.Context, store *PostgresStore, owner string,
	reminder companionReminder, now time.Time) error {
	tx, err := beginCompanionWrite(ctx, store, owner)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	sealedTitle, err := s.crypto.Seal(companionReminderTitleAAD(owner, reminder.ID), []byte(reminder.Title))
	if err != nil {
		return err
	}
	var sealedNote []byte
	if reminder.Note != "" {
		if sealedNote, err = s.crypto.Seal(companionReminderNoteAAD(owner, reminder.ID), []byte(reminder.Note)); err != nil {
			return err
		}
	}
	_, err = tx.ExecContext(ctx, `INSERT INTO harness.companion_reminders
		(owner_id,id,title_enc,note_enc,due_at,status,created_at,updated_at)
		VALUES ($1,$2,$3,$4,$5,$6,$7,$7)
		ON CONFLICT (owner_id,id) DO UPDATE SET title_enc=EXCLUDED.title_enc,
			note_enc=EXCLUDED.note_enc, due_at=EXCLUDED.due_at, status=EXCLUDED.status,
			updated_at=EXCLUDED.updated_at`,
		owner, reminder.ID, sealedTitle, sealedNote, reminder.DueAt, reminder.Status, now)
	if err != nil {
		return err
	}
	return tx.Commit()
}

// readCompanionReminder decrypts one stored follow-up. A follow-up that does
// not exist is reported as ErrNotFound, so the callers answer "not found"
// instead of a store failure.
func (s *Server) readCompanionReminder(ctx context.Context, store *PostgresStore, owner, id string) (companionReminder, error) {
	var reminder companionReminder
	var title, note []byte
	var due sql.NullTime
	err := store.db.QueryRowContext(ctx, `SELECT id, title_enc, note_enc, due_at, status, created_at
		FROM harness.companion_reminders WHERE owner_id=$1 AND id=$2`, owner, id).
		Scan(&reminder.ID, &title, &note, &due, &reminder.Status, &reminder.CreatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return companionReminder{}, ErrNotFound
	}
	if err != nil {
		return companionReminder{}, err
	}
	plainTitle, err := s.crypto.Open(companionReminderTitleAAD(owner, reminder.ID), title)
	if err != nil {
		return companionReminder{}, err
	}
	reminder.Title = string(plainTitle)
	if len(note) > 0 {
		plainNote, err := s.crypto.Open(companionReminderNoteAAD(owner, reminder.ID), note)
		if err != nil {
			return companionReminder{}, err
		}
		reminder.Note = string(plainNote)
	}
	if due.Valid {
		value := due.Time.UTC()
		reminder.DueAt = &value
	}
	reminder.CreatedAt = reminder.CreatedAt.UTC()
	return reminder, nil
}

// createCompanionReminder stores one new follow-up. The identifier is always
// generated by the server and the insert never overwrites an existing row, so
// a follow-up the traveler already has is never replaced.
func (s *Server) createCompanionReminder(ctx context.Context, store *PostgresStore, owner string,
	reminder companionReminder, now time.Time) error {
	tx, err := beginCompanionWrite(ctx, store, owner)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	sealedTitle, err := s.crypto.Seal(companionReminderTitleAAD(owner, reminder.ID), []byte(reminder.Title))
	if err != nil {
		return err
	}
	var sealedNote []byte
	if reminder.Note != "" {
		if sealedNote, err = s.crypto.Seal(companionReminderNoteAAD(owner, reminder.ID), []byte(reminder.Note)); err != nil {
			return err
		}
	}
	result, err := tx.ExecContext(ctx, `INSERT INTO harness.companion_reminders
		(owner_id,id,title_enc,note_enc,due_at,status,created_at,updated_at)
		VALUES ($1,$2,$3,$4,$5,$6,$7,$7)
		ON CONFLICT (owner_id,id) DO NOTHING`,
		owner, reminder.ID, sealedTitle, sealedNote, reminder.DueAt, reminder.Status, now)
	if err != nil {
		return err
	}
	affected, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if affected == 0 {
		return errCompanionReminderExists
	}
	return tx.Commit()
}

// updateCompanionReminderStatus marks one follow-up completed or cancelled.
func (s *Server) updateCompanionReminderStatus(ctx context.Context, store *PostgresStore, owner, id, status string, now time.Time) error {
	tx, err := beginCompanionWrite(ctx, store, owner)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	result, err := tx.ExecContext(ctx, `UPDATE harness.companion_reminders
		SET status=$3, updated_at=$4 WHERE owner_id=$1 AND id=$2`, owner, id, status, now)
	if err != nil {
		return err
	}
	affected, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if affected == 0 {
		return ErrNotFound
	}
	return tx.Commit()
}
