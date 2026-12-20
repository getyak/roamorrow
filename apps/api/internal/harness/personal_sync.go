package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"strings"

	"github.com/gin-gonic/gin"
)

// A client reads before writing. A stale writer receives the current document
// and must rebase its per-record edits. Empty bytes are durable removal markers.
type personalSyncRequest struct {
	Domain   string            `json:"domain"`
	Revision int64             `json:"revision"`
	Changes  map[string][]byte `json:"changes,omitempty"`
}

type personalSyncResponse struct {
	Revision int64             `json:"revision"`
	Applied  bool              `json:"applied"`
	Records  map[string][]byte `json:"records,omitempty"`
}

const personalSyncLimit = 10 << 20

var errPersonalSize = errors.New("personal sync quota exceeded")
var errPersonalRollback = errors.New("personal sync server revision behind device")

func (r personalSyncRequest) valid() bool {
	if r.Domain != "preferences" && r.Domain != "places" && r.Domain != "trips" && r.Domain != "notes" {
		return false
	}
	if r.Revision < 0 || len(r.Changes) > 50000 {
		return false
	}
	for k, v := range r.Changes {
		if len(k) == 0 || len(k) > 512 || strings.ContainsRune(k, 0) || v == nil || (len(v) > 0 && !json.Valid(v)) {
			return false
		}
	}
	return true
}

func (s *Server) handlePersonalSync(c *gin.Context) {
	c.Header("Cache-Control", "no-store")
	identity, _ := IdentityFrom(c)
	if !footprintUUID.MatchString(identity.ID) {
		failJSON(c, 403, "account required")
		return
	}
	var req personalSyncRequest
	if decodeStrict(c, &req, personalSyncLimit) != nil || !req.valid() {
		failJSON(c, 400, "invalid sync request")
		return
	}
	store, ok := s.store.(*PostgresStore)
	if !ok || store == nil || store.db == nil || s.personalCipher == nil {
		failJSON(c, 503, "sync unavailable")
		return
	}
	out, err := store.syncPersonal(c.Request.Context(), strings.ToLower(identity.ID), s.personalCipher, req)
	switch {
	case errors.Is(err, errAgentMemoryAccountDeleting):
		failJSON(c, 410, "account deletion requested")
	case errors.Is(err, errPersonalSize):
		failJSON(c, 413, "sync quota exceeded")
	case errors.Is(err, errPersonalRollback):
		failJSON(c, http.StatusConflict, "sync server revision behind device")
	case err != nil:
		failJSON(c, 503, "sync unavailable")
	default:
		c.JSON(http.StatusOK, out)
	}
}

func (s *PostgresStore) syncPersonal(ctx context.Context, owner string, cipher *Cipher, req personalSyncRequest) (personalSyncResponse, error) {
	var out personalSyncResponse
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return out, err
	}
	defer tx.Rollback()
	if req.Domain == "places" {
		if err = lockFootprintJournal(ctx, tx, owner); err != nil {
			return out, err
		}
	}
	if err = lockAgentMemory(ctx, tx, owner); err != nil {
		return out, err
	}
	var deleting bool
	if err = tx.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM harness.account_deletion_requests WHERE user_id=$1)`, owner).Scan(&deleting); err != nil {
		return out, err
	}
	if deleting {
		return out, errAgentMemoryAccountDeleting
	}
	var sealed []byte
	err = tx.QueryRowContext(ctx, `SELECT revision,payload FROM harness.personal_sync WHERE user_id=$1 AND domain=$2`, owner, req.Domain).Scan(&out.Revision, &sealed)
	if err != nil && err != sql.ErrNoRows {
		return out, err
	}
	// A new or restored server can be behind this device. Returning its older
	// document as a conflict would turn missing records into local deletions.
	if req.Revision > out.Revision {
		return out, errPersonalRollback
	}
	out.Applied = req.Revision == out.Revision
	if out.Applied && len(req.Changes) == 0 {
		return out, tx.Commit()
	}
	aad := func() []byte {
		return TokenAAD(owner, "personal/v1/"+req.Domain+"/"+strconv.FormatInt(out.Revision, 10))
	}
	records := map[string][]byte{}
	if out.Revision > 0 {
		raw, err := cipher.Open(aad(), sealed)
		if err != nil {
			return out, err
		}
		if err = json.Unmarshal(raw, &records); err != nil {
			return out, err
		}
	}
	if !out.Applied {
		out.Records = records
		return out, tx.Commit()
	}
	for k, v := range req.Changes {
		records[k] = v
	}
	raw, err := json.Marshal(records)
	if err != nil {
		return out, err
	}
	if len(raw) > personalSyncLimit-1024 || len(records) > 50000 {
		return out, errPersonalSize
	}
	out.Revision++
	sealed, err = cipher.Seal(aad(), raw)
	if err != nil {
		return out, err
	}
	_, err = tx.ExecContext(ctx, `INSERT INTO harness.personal_sync(user_id,domain,revision,payload) VALUES($1,$2,$3,$4)
 ON CONFLICT(user_id,domain) DO UPDATE SET revision=EXCLUDED.revision,payload=EXCLUDED.payload`, owner, req.Domain, out.Revision, sealed)
	if err != nil {
		return out, err
	}
	return out, tx.Commit()
}
