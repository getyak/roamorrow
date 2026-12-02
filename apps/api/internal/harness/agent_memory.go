package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
)

const (
	agentMemoryMaxRecords = 200
	agentMemoryMaxBody    = 3 * 1024 * 1024
	agentMemoryInitial    = "00000000-0000-0000-0000-000000000000"
)

var errAgentMemoryAccountDeleting = errors.New("account deletion requested")

type agentMemoryRecord struct {
	SessionID  string    `json:"sessionID"`
	Scope      string    `json:"scope"`
	TurnID     string    `json:"turnID"`
	OccurredAt time.Time `json:"occurredAt"`
	UserText   string    `json:"userText"`
	CityCode   *string   `json:"cityCode,omitempty"`
}

type agentMemoryRequest struct {
	Generation        string              `json:"generation"`
	ClearTo           string              `json:"clearTo"`
	IncludeRecords    *bool               `json:"includeRecords"`
	ForgottenSessions []string            `json:"forgottenSessions"`
	Records           []agentMemoryRecord `json:"records"`
}

type agentMemoryResponse struct {
	Generation string              `json:"generation"`
	Records    []agentMemoryRecord `json:"records"`
}

func validAgentMemoryKey(value string) bool {
	return len(value) > 0 && len(value) <= 160 && strings.IndexByte(value, 0) == -1
}

func (input *agentMemoryRequest) valid() bool {
	input.Generation = strings.ToLower(input.Generation)
	input.ClearTo = strings.ToLower(input.ClearTo)
	if input.Generation == "" {
		return input.ClearTo == "" && len(input.ForgottenSessions) == 0 && len(input.Records) == 0
	}
	if !footprintUUID.MatchString(input.Generation) ||
		(input.ClearTo != "" && (!footprintUUID.MatchString(input.ClearTo) || input.ClearTo == agentMemoryInitial || input.ClearTo == input.Generation)) ||
		len(input.ForgottenSessions) > agentMemoryMaxRecords || len(input.Records) > agentMemoryMaxRecords {
		return false
	}
	for _, id := range input.ForgottenSessions {
		if !validAgentMemoryKey(id) {
			return false
		}
	}
	for i := range input.Records {
		record := &input.Records[i]
		record.TurnID = strings.ToLower(record.TurnID)
		if !validAgentMemoryKey(record.SessionID) || !validAgentMemoryKey(record.Scope) ||
			(record.Scope != "global" && !strings.HasPrefix(record.Scope, "experience:")) ||
			!footprintUUID.MatchString(record.TurnID) || record.OccurredAt.Year() < 1970 || record.OccurredAt.Year() > 2200 ||
			len(record.UserText) > 1024 || strings.TrimSpace(record.UserText) == "" ||
			(record.CityCode != nil && len(*record.CityCode) > 80) {
			return false
		}
	}
	return true
}

func (s *Server) handleAgentMemorySync(c *gin.Context) {
	c.Header("Cache-Control", "no-store")
	owner, _ := IdentityFrom(c)
	if !footprintUUID.MatchString(owner.ID) {
		failJSON(c, http.StatusForbidden, "account required")
		return
	}
	var input agentMemoryRequest
	if decodeStrict(c, &input, agentMemoryMaxBody) != nil || !input.valid() {
		failJSON(c, http.StatusBadRequest, "invalid memory sync request")
		return
	}
	store, ok := s.store.(*PostgresStore)
	if !ok || store == nil || store.db == nil || s.crypto == nil {
		failJSON(c, http.StatusServiceUnavailable, "memory sync unavailable")
		return
	}
	response, err := store.syncAgentMemory(c.Request.Context(), strings.ToLower(owner.ID), s.crypto, input)
	switch {
	case errors.Is(err, errAgentMemoryAccountDeleting):
		failJSON(c, http.StatusGone, "account deletion requested")
	case err != nil:
		failJSON(c, http.StatusServiceUnavailable, "memory sync unavailable")
	default:
		c.JSON(http.StatusOK, response)
	}
}

func lockAgentMemory(ctx context.Context, tx *sql.Tx, owner string) error {
	_, err := tx.ExecContext(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 623719))`, strings.ToLower(owner))
	return err
}

func (s *PostgresStore) syncAgentMemory(ctx context.Context, owner string, crypto *Cipher, input agentMemoryRequest) (agentMemoryResponse, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return agentMemoryResponse{}, err
	}
	defer tx.Rollback()
	if err := lockAgentMemory(ctx, tx, owner); err != nil {
		return agentMemoryResponse{}, err
	}
	var deleting bool
	if err := tx.QueryRowContext(ctx, `SELECT EXISTS (
		SELECT 1 FROM harness.account_deletion_requests WHERE user_id=$1)`, owner).Scan(&deleting); err != nil {
		return agentMemoryResponse{}, err
	}
	if deleting {
		return agentMemoryResponse{}, errAgentMemoryAccountDeleting
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO harness.agent_memory_owners (user_id, generation)
		VALUES ($1, $2) ON CONFLICT DO NOTHING`, owner, agentMemoryInitial); err != nil {
		return agentMemoryResponse{}, err
	}
	var generation string
	if err := tx.QueryRowContext(ctx, `SELECT generation FROM harness.agent_memory_owners WHERE user_id=$1`, owner).Scan(&generation); err != nil {
		return agentMemoryResponse{}, err
	}
	if input.ClearTo != "" && input.Generation == generation {
		if err := resetAgentMemory(ctx, tx, owner, input.ClearTo); err != nil {
			return agentMemoryResponse{}, err
		}
		generation = input.ClearTo
	}
	// A replay of an already acknowledged clear can add the new generation's
	// turns. An older device cannot write across a different clear boundary.
	if input.Generation == generation || input.ClearTo == generation {
		if err := applyAgentMemoryChanges(ctx, tx, owner, crypto, input); err != nil {
			return agentMemoryResponse{}, err
		}
	}
	records := make([]agentMemoryRecord, 0)
	if input.IncludeRecords == nil || *input.IncludeRecords {
		records, err = readAgentMemory(ctx, tx, owner, crypto)
		if err != nil {
			return agentMemoryResponse{}, err
		}
	}
	return agentMemoryResponse{Generation: generation, Records: records}, tx.Commit()
}

func resetAgentMemory(ctx context.Context, tx *sql.Tx, owner, generation string) error {
	for _, query := range []string{
		`DELETE FROM harness.agent_memory_turns WHERE user_id=$1`,
		`DELETE FROM harness.agent_memory_forgotten_sessions WHERE user_id=$1`,
	} {
		if _, err := tx.ExecContext(ctx, query, owner); err != nil {
			return err
		}
	}
	_, err := tx.ExecContext(ctx, `UPDATE harness.agent_memory_owners SET generation=$2 WHERE user_id=$1`, owner, generation)
	return err
}

func applyAgentMemoryChanges(ctx context.Context, tx *sql.Tx, owner string, crypto *Cipher, input agentMemoryRequest) error {
	for _, id := range input.ForgottenSessions {
		if _, err := tx.ExecContext(ctx, `INSERT INTO harness.agent_memory_forgotten_sessions (user_id, session_id)
			VALUES ($1, $2) ON CONFLICT DO NOTHING`, owner, id); err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, `DELETE FROM harness.agent_memory_turns WHERE user_id=$1 AND session_id=$2`, owner, id); err != nil {
			return err
		}
	}
	for _, record := range input.Records {
		wire, err := json.Marshal(record)
		if err != nil {
			return err
		}
		sealed, err := crypto.Seal(agentMemoryAAD(owner, record.SessionID, record.TurnID), wire)
		if err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, `INSERT INTO harness.agent_memory_turns
			(user_id, session_id, turn_id, occurred_at, payload)
			SELECT $1, $2, $3, $4, $5
			WHERE NOT EXISTS (
				SELECT 1 FROM harness.agent_memory_forgotten_sessions WHERE user_id=$1 AND session_id=$2
			) ON CONFLICT DO NOTHING`, owner, record.SessionID, record.TurnID, record.OccurredAt, sealed); err != nil {
			return err
		}
	}
	if len(input.Records) == 0 {
		return nil
	}
	_, err := tx.ExecContext(ctx, `DELETE FROM harness.agent_memory_turns
		WHERE user_id=$1 AND (session_id, turn_id) IN (
			SELECT session_id, turn_id FROM harness.agent_memory_turns WHERE user_id=$1
			ORDER BY occurred_at DESC, session_id DESC, turn_id DESC OFFSET $2
		)`, owner, agentMemoryMaxRecords)
	return err
}

func readAgentMemory(ctx context.Context, tx *sql.Tx, owner string, crypto *Cipher) ([]agentMemoryRecord, error) {
	rows, err := tx.QueryContext(ctx, `SELECT session_id, turn_id, payload FROM harness.agent_memory_turns
		WHERE user_id=$1 ORDER BY occurred_at, session_id, turn_id LIMIT $2`, owner, agentMemoryMaxRecords)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := make([]agentMemoryRecord, 0)
	for rows.Next() {
		var sessionID, turnID string
		var payload []byte
		if err := rows.Scan(&sessionID, &turnID, &payload); err != nil {
			return nil, err
		}
		plaintext, err := crypto.Open(agentMemoryAAD(owner, sessionID, turnID), payload)
		if err != nil {
			return nil, err
		}
		var record agentMemoryRecord
		if err := json.Unmarshal(plaintext, &record); err != nil {
			return nil, err
		}
		result = append(result, record)
	}
	return result, rows.Err()
}

func agentMemoryAAD(owner, session, turn string) []byte {
	return TokenAAD(owner, "agent-memory/v1|"+turn+"|"+session)
}
