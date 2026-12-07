package harness

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"math"
	"net/http"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
)

const (
	workspaceMaxBody    = 384 * 1024
	workspaceMaxDevices = 6
	workspaceMaxTurns   = 60
)

type workspacePlace struct {
	ID        string  `json:"id"`
	Name      string  `json:"name"`
	Latitude  float64 `json:"latitude"`
	Longitude float64 `json:"longitude"`
}

type workspaceTurn struct {
	ID            string           `json:"id"`
	OccurredAt    time.Time        `json:"occurredAt"`
	UserText      string           `json:"userText"`
	AssistantText string           `json:"assistantText"`
	Places        []workspacePlace `json:"places"`
}

type workspaceRequest struct {
	DeviceID   string           `json:"deviceID"`
	Generation string           `json:"generation,omitempty"`
	ClearTo    string           `json:"clearTo,omitempty"`
	Turns      *[]workspaceTurn `json:"turns,omitempty"`
}

type workspaceResponse struct {
	Generation string          `json:"generation"`
	Applied    bool            `json:"applied"`
	Turns      []workspaceTurn `json:"turns"`
}

func (input *workspaceRequest) valid() bool {
	input.DeviceID = strings.ToLower(input.DeviceID)
	input.Generation = strings.ToLower(input.Generation)
	input.ClearTo = strings.ToLower(input.ClearTo)
	if !footprintUUID.MatchString(input.DeviceID) {
		return false
	}
	if input.Generation == "" {
		return input.ClearTo == "" && input.Turns == nil
	}
	if !footprintUUID.MatchString(input.Generation) {
		return false
	}
	if input.ClearTo != "" {
		return input.Turns == nil && input.ClearTo != input.Generation &&
			input.ClearTo != agentMemoryInitial && footprintUUID.MatchString(input.ClearTo)
	}
	if input.Turns == nil {
		return true
	}
	if len(*input.Turns) > workspaceMaxTurns {
		return false
	}
	turnIDs := make(map[string]bool, len(*input.Turns))
	for i := range *input.Turns {
		turn := &(*input.Turns)[i]
		turn.ID = strings.ToLower(turn.ID)
		if !footprintUUID.MatchString(turn.ID) || turnIDs[turn.ID] ||
			turn.OccurredAt.Year() < 1970 || turn.OccurredAt.Year() > 2200 ||
			!validWorkspaceText(turn.UserText, 8192) || !validWorkspaceText(turn.AssistantText, 24000) ||
			len(turn.Places) > 12 {
			return false
		}
		turnIDs[turn.ID] = true
		places := make(map[string]bool, len(turn.Places))
		for _, place := range turn.Places {
			if !validWorkspaceText(place.ID, 256) || places[place.ID] || !validWorkspaceText(place.Name, 512) ||
				math.IsNaN(place.Latitude) || math.IsNaN(place.Longitude) ||
				math.Abs(place.Latitude) > 90 || math.Abs(place.Longitude) > 180 {
				return false
			}
			places[place.ID] = true
		}
	}
	payload, err := encodeWorkspaceJSON(*input.Turns)
	return err == nil && len(payload) <= workspaceMaxBody
}

func encodeWorkspaceJSON(value any) ([]byte, error) {
	var buffer bytes.Buffer
	encoder := json.NewEncoder(&buffer)
	encoder.SetEscapeHTML(false)
	err := encoder.Encode(value)
	return buffer.Bytes(), err
}

func validWorkspaceText(value string, limit int) bool {
	return len(value) <= limit && strings.TrimSpace(value) != "" && strings.IndexByte(value, 0) < 0
}

func (s *Server) handleCompanionWorkspace(c *gin.Context) {
	c.Header("Cache-Control", "no-store")
	owner, _ := IdentityFrom(c)
	if !footprintUUID.MatchString(owner.ID) {
		failJSON(c, http.StatusForbidden, "account required")
		return
	}
	var input workspaceRequest
	if decodeStrict(c, &input, workspaceMaxBody) != nil || !input.valid() {
		failJSON(c, http.StatusBadRequest, "invalid workspace request")
		return
	}
	store, ok := s.store.(*PostgresStore)
	if !ok || store == nil || store.db == nil || s.crypto == nil {
		failJSON(c, http.StatusServiceUnavailable, "workspace unavailable")
		return
	}
	receipt, err := store.syncCompanionWorkspace(c.Request.Context(), strings.ToLower(owner.ID), s.crypto, input)
	switch {
	case errors.Is(err, errAgentMemoryAccountDeleting):
		failJSON(c, http.StatusGone, "account deletion requested")
	case err != nil:
		failJSON(c, http.StatusServiceUnavailable, "workspace unavailable")
	default:
		payload, err := encodeWorkspaceJSON(receipt)
		if err != nil {
			failJSON(c, http.StatusServiceUnavailable, "workspace unavailable")
			return
		}
		c.Header("X-Content-Type-Options", "nosniff")
		c.Data(http.StatusOK, "application/json; charset=utf-8", payload)
	}
}

func (s *PostgresStore) syncCompanionWorkspace(ctx context.Context, owner string, cipher *Cipher,
	input workspaceRequest) (workspaceResponse, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return workspaceResponse{}, err
	}
	defer tx.Rollback()
	// Account deletion holds the same lock while it removes private Agent data.
	if err := lockAgentMemory(ctx, tx, owner); err != nil {
		return workspaceResponse{}, err
	}
	var deleting bool
	if err := tx.QueryRowContext(ctx, `SELECT EXISTS (
		SELECT 1 FROM harness.account_deletion_requests WHERE user_id=$1)`, owner).Scan(&deleting); err != nil {
		return workspaceResponse{}, err
	}
	if deleting {
		return workspaceResponse{}, errAgentMemoryAccountDeleting
	}

	receipt := workspaceResponse{Generation: agentMemoryInitial, Turns: []workspaceTurn{}}
	err = tx.QueryRowContext(ctx, `SELECT generation FROM harness.companion_workspace_owners
		WHERE user_id=$1`, owner).Scan(&receipt.Generation)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return workspaceResponse{}, err
	}
	if input.ClearTo != "" && input.ClearTo == receipt.Generation {
		receipt.Applied = true
	} else if input.Generation == receipt.Generation {
		if err := applyWorkspaceChange(ctx, tx, owner, cipher, input, &receipt); err != nil {
			return workspaceResponse{}, err
		}
	}
	receipt.Turns, err = readWorkspaceTurns(ctx, tx, owner, cipher)
	if err != nil {
		return workspaceResponse{}, err
	}
	return receipt, tx.Commit()
}

func applyWorkspaceChange(ctx context.Context, tx *sql.Tx, owner string, cipher *Cipher,
	input workspaceRequest, receipt *workspaceResponse) error {
	if input.Turns == nil && input.ClearTo == "" {
		return nil
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO harness.companion_workspace_owners (user_id, generation)
		VALUES ($1, $2) ON CONFLICT DO NOTHING`, owner, receipt.Generation); err != nil {
		return err
	}
	if input.ClearTo != "" {
		if _, err := tx.ExecContext(ctx, `DELETE FROM harness.companion_workspace_devices WHERE user_id=$1`, owner); err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, `UPDATE harness.companion_workspace_owners SET generation=$2 WHERE user_id=$1`,
			owner, input.ClearTo); err != nil {
			return err
		}
		receipt.Generation = input.ClearTo
	} else if err := saveWorkspaceDevice(ctx, tx, owner, cipher, input.DeviceID, *input.Turns); err != nil {
		return err
	}
	receipt.Applied = true
	return nil
}

func saveWorkspaceDevice(ctx context.Context, tx *sql.Tx, owner string, cipher *Cipher, device string, turns []workspaceTurn) error {
	if len(turns) == 0 {
		_, err := tx.ExecContext(ctx, `DELETE FROM harness.companion_workspace_devices
			WHERE user_id=$1 AND device_id=$2`, owner, device)
		return err
	}
	raw, err := encodeWorkspaceJSON(turns)
	if err != nil {
		return err
	}
	sealed, err := cipher.Seal(workspaceAAD(owner, device), raw)
	if err != nil {
		return err
	}
	if _, err = tx.ExecContext(ctx, `INSERT INTO harness.companion_workspace_devices (user_id, device_id, payload)
		VALUES ($1, $2, $3) ON CONFLICT (user_id, device_id) DO UPDATE
		SET payload=EXCLUDED.payload, updated_at=clock_timestamp()`, owner, device, sealed); err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx, `DELETE FROM harness.companion_workspace_devices WHERE user_id=$1 AND device_id IN (
		SELECT device_id FROM harness.companion_workspace_devices WHERE user_id=$1
		ORDER BY updated_at DESC, device_id OFFSET $2)`, owner, workspaceMaxDevices)
	return err
}

func readWorkspaceTurns(ctx context.Context, tx *sql.Tx, owner string, cipher *Cipher) ([]workspaceTurn, error) {
	rows, err := tx.QueryContext(ctx, `SELECT device_id, payload FROM harness.companion_workspace_devices
		WHERE user_id=$1 ORDER BY updated_at DESC, device_id LIMIT $2`, owner, workspaceMaxDevices)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := make([]workspaceTurn, 0)
	seen := make(map[string]bool)
	for rows.Next() {
		var device string
		var payload []byte
		if err := rows.Scan(&device, &payload); err != nil {
			return nil, err
		}
		raw, err := cipher.Open(workspaceAAD(owner, device), payload)
		if err != nil {
			return nil, err
		}
		var turns []workspaceTurn
		if err := json.Unmarshal(raw, &turns); err != nil {
			return nil, err
		}
		for _, turn := range turns {
			if !seen[turn.ID] {
				seen[turn.ID] = true
				result = append(result, turn)
			}
		}
	}
	return result, rows.Err()
}

func workspaceAAD(owner, device string) []byte {
	return []byte("companion-workspace/" + owner + "/" + device)
}
