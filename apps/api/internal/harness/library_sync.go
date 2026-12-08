package harness

import (
	"bytes"
	"crypto/sha256"
	"database/sql"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/gin-gonic/gin"
)

const libraryPageSize = 100

type libraryMutation struct {
	ID        string          `json:"mutation_id"`
	Kind      string          `json:"kind"`
	UpdatedAt time.Time       `json:"modified_at"`
	Value     json.RawMessage `json:"record"`
	recordID  string
	digest    [32]byte
}

type libraryFavorite struct {
	ExperienceID string     `json:"experience_id"`
	FavoritedAt  *time.Time `json:"favorited_at"`
}

type libraryCompletion struct {
	ExperienceID string    `json:"experience_id"`
	CompletedAt  time.Time `json:"completed_at"`
}

type libraryItinerary struct {
	ID               string    `json:"id"`
	Title            string    `json:"title"`
	CityCode         string    `json:"city_code"`
	StartDate        string    `json:"start_date"`
	EndDate          string    `json:"end_date"`
	ExperienceIDs    []string  `json:"experience_ids"`
	Note             *string   `json:"note,omitempty"`
	OpenToCompanions bool      `json:"open_to_companions"`
	IsDeleted        bool      `json:"is_deleted"`
	CreatedAt        time.Time `json:"created_at"`
}

type libraryChange struct {
	Cursor    int64           `json:"cursor"`
	Kind      string          `json:"kind"`
	UpdatedAt time.Time       `json:"modified_at"`
	Value     json.RawMessage `json:"record"`
}

type libraryAcknowledgement struct {
	MutationID string        `json:"mutation_id"`
	Superseded bool          `json:"superseded"`
	Current    libraryChange `json:"current"`
}

var errInvalidLibraryRecord = errors.New("invalid library record")

func decodeLibraryRecord(raw json.RawMessage, target any) error {
	if len(raw) > 32<<10 || !bytes.HasPrefix(bytes.TrimSpace(raw), []byte("{")) {
		return errInvalidLibraryRecord
	}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(target); err != nil {
		return err
	}
	if err := decoder.Decode(new(any)); err != io.EOF {
		return errInvalidLibraryRecord
	}
	return nil
}

func validLibraryID(value string) bool {
	return value != "" && value == strings.TrimSpace(value) && len(value) <= 192 && !strings.ContainsRune(value, '\x00')
}

func (mutation *libraryMutation) prepare(now time.Time) error {
	if !footprintUUID.MatchString(mutation.ID) || mutation.UpdatedAt.IsZero() || mutation.UpdatedAt.After(now.Add(5*time.Minute)) {
		return errInvalidLibraryRecord
	}
	mutation.ID = strings.ToLower(mutation.ID)
	mutation.UpdatedAt = mutation.UpdatedAt.UTC().Truncate(time.Microsecond)
	var canonical any
	switch mutation.Kind {
	case "favorite":
		var submitted struct {
			ExperienceID string          `json:"experience_id"`
			FavoritedAt  json.RawMessage `json:"favorited_at"`
		}
		if decodeLibraryRecord(mutation.Value, &submitted) != nil || !validLibraryID(submitted.ExperienceID) {
			return errInvalidLibraryRecord
		}
		record := libraryFavorite{ExperienceID: submitted.ExperienceID}
		// An omitted timestamp is an invalid request. Only explicit null
		// represents removing a saved place.
		if json.Unmarshal(submitted.FavoritedAt, &record.FavoritedAt) != nil ||
			(record.FavoritedAt != nil && (record.FavoritedAt.IsZero() || record.FavoritedAt.Truncate(time.Microsecond).After(mutation.UpdatedAt))) {
			return errInvalidLibraryRecord
		}
		if record.FavoritedAt != nil {
			favoritedAt := record.FavoritedAt.UTC().Truncate(time.Microsecond)
			record.FavoritedAt = &favoritedAt
		}
		mutation.recordID, canonical = record.ExperienceID, record
	case "completion":
		var record libraryCompletion
		if decodeLibraryRecord(mutation.Value, &record) != nil || !validLibraryID(record.ExperienceID) ||
			record.CompletedAt.IsZero() || record.CompletedAt.Truncate(time.Microsecond).After(mutation.UpdatedAt) {
			return errInvalidLibraryRecord
		}
		record.CompletedAt = record.CompletedAt.UTC().Truncate(time.Microsecond)
		mutation.recordID = record.ExperienceID + ":" + record.CompletedAt.Format(time.RFC3339Nano)
		canonical = record
	case "itinerary":
		var record libraryItinerary
		if decodeLibraryRecord(mutation.Value, &record) != nil || !record.valid(mutation.UpdatedAt) {
			return errInvalidLibraryRecord
		}
		record.CreatedAt = record.CreatedAt.UTC().Truncate(time.Microsecond)
		if record.IsDeleted {
			record = libraryItinerary{ID: record.ID, IsDeleted: true, CreatedAt: record.CreatedAt}
		}
		mutation.recordID, canonical = record.ID, record
	default:
		return errInvalidLibraryRecord
	}
	record, err := json.Marshal(canonical)
	if err != nil {
		return err
	}
	mutation.Value = record
	envelope, err := json.Marshal(mutation)
	if err != nil {
		return err
	}
	mutation.digest = sha256.Sum256(envelope)
	return nil
}

func (record libraryItinerary) valid(modified time.Time) bool {
	if !validLibraryID(record.ID) || record.CreatedAt.IsZero() || record.CreatedAt.Truncate(time.Microsecond).After(modified) {
		return false
	}
	if record.IsDeleted {
		return true
	}
	start, firstErr := time.Parse(time.DateOnly, record.StartDate)
	end, lastErr := time.Parse(time.DateOnly, record.EndDate)
	if firstErr != nil || lastErr != nil || end.Before(start) || !validLibraryID(record.CityCode) ||
		strings.TrimSpace(record.Title) == "" || strings.ContainsRune(record.Title, '\x00') ||
		utf8.RuneCountInString(record.Title) > 300 ||
		(record.Note != nil && (strings.ContainsRune(*record.Note, '\x00') || utf8.RuneCountInString(*record.Note) > 4000)) ||
		record.ExperienceIDs == nil || len(record.ExperienceIDs) > 100 {
		return false
	}
	for _, id := range record.ExperienceIDs {
		if !validLibraryID(id) {
			return false
		}
	}
	return true
}

func (s *Server) registerLibrarySync(r *gin.Engine) {
	if s.accountAuth == nil {
		return
	}
	library := r.Group("/v1/library", s.AuthMiddleware)
	library.GET("/sync", s.readLibrary)
	library.POST("/sync", s.writeLibrary)
}

func (s *Server) writeLibrary(c *gin.Context) {
	var request struct {
		Mutations []libraryMutation `json:"mutations"`
	}
	if decodeStrict(c, &request, 256<<10) != nil || len(request.Mutations) == 0 || len(request.Mutations) > libraryPageSize {
		failJSON(c, http.StatusBadRequest, "invalid library batch")
		return
	}
	now := s.now()
	for i := range request.Mutations {
		if request.Mutations[i].prepare(now) != nil {
			failJSON(c, http.StatusBadRequest, "invalid library mutation")
			return
		}
	}
	identity, _ := IdentityFrom(c)
	ctx := c.Request.Context()
	transaction, err := s.accountAuth.db.BeginTx(ctx, nil)
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "library unavailable")
		return
	}
	defer transaction.Rollback()

	// Serialize each account's commits before allocating a database cursor.
	// A reader must never observe a higher cursor while a lower one can still commit.
	var owner string
	err = transaction.QueryRowContext(ctx, `SELECT id::text FROM harness.accounts
		WHERE id=$1 AND disabled_at IS NULL FOR UPDATE`, identity.ID).Scan(&owner)
	if errors.Is(err, sql.ErrNoRows) {
		failJSON(c, http.StatusUnauthorized, "account unavailable")
		return
	}
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "library unavailable")
		return
	}
	for _, mutation := range request.Mutations {
		var digest []byte
		err = transaction.QueryRowContext(ctx, `INSERT INTO harness.library_mutations (owner_id, mutation_id, request_digest)
			VALUES ($1, $2, $3) ON CONFLICT (owner_id, mutation_id) DO NOTHING RETURNING request_digest`,
			owner, mutation.ID, mutation.digest[:]).Scan(&digest)
		if errors.Is(err, sql.ErrNoRows) {
			err = transaction.QueryRowContext(ctx, `SELECT request_digest FROM harness.library_mutations
				WHERE owner_id=$1 AND mutation_id=$2`, owner, mutation.ID).Scan(&digest)
			if err == nil && !bytes.Equal(digest, mutation.digest[:]) {
				failJSON(c, http.StatusConflict, "library mutation ID already used")
				return
			}
			if err == nil {
				continue
			}
		}
		if err != nil {
			failJSON(c, http.StatusServiceUnavailable, "library unavailable")
			return
		}
		_, err = transaction.ExecContext(ctx, `INSERT INTO harness.library_records AS current
			(owner_id, kind, record_id, modified_at, mutation_id, payload) VALUES ($1,$2,$3,$4,$5,$6)
			ON CONFLICT (owner_id, kind, record_id) DO UPDATE SET modified_at=EXCLUDED.modified_at,
				mutation_id=EXCLUDED.mutation_id, payload=EXCLUDED.payload, change_id=DEFAULT
			WHERE (current.modified_at, current.mutation_id)<(EXCLUDED.modified_at, EXCLUDED.mutation_id)`,
			owner, mutation.Kind, mutation.recordID, mutation.UpdatedAt, mutation.ID, string(mutation.Value))
		if err != nil {
			failJSON(c, http.StatusServiceUnavailable, "library unavailable")
			return
		}
	}
	acknowledgements := make([]libraryAcknowledgement, 0, len(request.Mutations))
	for _, mutation := range request.Mutations {
		ack := libraryAcknowledgement{MutationID: mutation.ID}
		var winningMutation string
		err = transaction.QueryRowContext(ctx, `
			SELECT change_id, kind, modified_at, payload, mutation_id::text FROM harness.library_records
			WHERE owner_id=$1 AND kind=$2 AND record_id=$3`, owner, mutation.Kind, mutation.recordID).
			Scan(&ack.Current.Cursor, &ack.Current.Kind, &ack.Current.UpdatedAt, &ack.Current.Value, &winningMutation)
		if err != nil {
			failJSON(c, http.StatusServiceUnavailable, "library unavailable")
			return
		}
		// Returning the winner also corrects an optimistic edit after that
		// client has already pulled this row's cursor.
		ack.Superseded = winningMutation != mutation.ID
		acknowledgements = append(acknowledgements, ack)
	}
	if transaction.Commit() != nil {
		failJSON(c, http.StatusServiceUnavailable, "library unavailable")
		return
	}
	c.Header("Cache-Control", "no-store")
	c.JSON(http.StatusOK, gin.H{"acknowledgements": acknowledgements})
}

func (s *Server) readLibrary(c *gin.Context) {
	after, err := strconv.ParseInt(c.DefaultQuery("after", "0"), 10, 64)
	if err != nil || after < 0 {
		failJSON(c, http.StatusBadRequest, "invalid library cursor")
		return
	}
	identity, _ := IdentityFrom(c)
	rows, err := s.accountAuth.db.QueryContext(c.Request.Context(), `
		SELECT r.change_id, r.kind, r.modified_at, r.payload
		FROM harness.library_records r JOIN harness.accounts a ON a.id=r.owner_id
		WHERE r.owner_id=$1 AND a.disabled_at IS NULL AND r.change_id>$2 ORDER BY r.change_id LIMIT $3`,
		identity.ID, after, libraryPageSize+1)
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "library unavailable")
		return
	}
	defer rows.Close()
	records := make([]libraryChange, 0, libraryPageSize)
	hasMore := false
	for rows.Next() {
		if len(records) == libraryPageSize {
			hasMore = true
			break
		}
		var record libraryChange
		if rows.Scan(&record.Cursor, &record.Kind, &record.UpdatedAt, &record.Value) != nil {
			failJSON(c, http.StatusServiceUnavailable, "library unavailable")
			return
		}
		after = record.Cursor
		records = append(records, record)
	}
	if rows.Err() != nil {
		failJSON(c, http.StatusServiceUnavailable, "library unavailable")
		return
	}
	c.Header("Cache-Control", "no-store")
	c.JSON(http.StatusOK, gin.H{"records": records, "next_cursor": after, "has_more": hasMore})
}
