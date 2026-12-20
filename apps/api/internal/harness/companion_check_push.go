package harness

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"strings"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
	"github.com/gin-gonic/gin"
)

type checkPushSender func(context.Context, dailybrief.Delivery) briefPushOutcome

// nullableDevice keeps an unknown device empty instead of storing a blank id.
func nullableDevice(id string) any {
	if id == "" {
		return nil
	}
	return id
}

func (s *Server) checkDevice(c *gin.Context) {
	var b struct {
		Token, Environment string
		Enabled            bool
	}
	id := strings.ToLower(c.Param("id"))
	if !dailybrief.ValidID(id) || decodeStrict(c, &b, 2048) != nil {
		c.AbortWithStatus(400)
		return
	}
	owner, _ := IdentityFrom(c)
	ctx := c.Request.Context()
	tx, err := beginCompanionWrite(ctx, s.companionRuns.postgres, owner.ID)
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	defer tx.Rollback()
	if !b.Enabled {
		_, err = tx.ExecContext(ctx, `DELETE FROM harness.companion_check_devices WHERE owner_id=$1 AND id=$2`, owner.ID, id)
	} else {
		token := strings.ToLower(b.Token)
		if _, e := hex.DecodeString(token); e != nil || token == "" || len(token) > 1024 || (b.Environment != "development" && b.Environment != "production") {
			c.AbortWithStatus(400)
			return
		}
		if s.checkPush == nil {
			c.AbortWithStatus(503)
			return
		}
		blob, e := s.crypto.Seal(TokenAAD(owner.ID, "check-device/"+id), []byte(token))
		if e != nil {
			dailyBriefError(c, e)
			return
		}
		hash := sha256.Sum256([]byte(token))
		// A token cannot stay bound to two accounts, even across reinstalls.
		_, err = tx.ExecContext(ctx, `DELETE FROM harness.companion_check_devices WHERE token_hash=$1 AND (owner_id<>$2 OR id<>$3)`, hash[:], owner.ID, id)
		if err == nil {
			_, err = tx.ExecContext(ctx, `INSERT INTO harness.companion_check_devices AS d(owner_id,id,binding,token_hash,token_enc,environment,expires_at)
    VALUES($1,$2,gen_random_uuid(),$3,$4,$5,$6)
    ON CONFLICT(owner_id,id) DO UPDATE SET
      binding=CASE WHEN d.token_hash=excluded.token_hash AND d.environment=excluded.environment AND d.expires_at>$7 THEN d.binding ELSE excluded.binding END,
      token_hash=excluded.token_hash,token_enc=excluded.token_enc,environment=excluded.environment,expires_at=excluded.expires_at`, owner.ID, id, hash[:], blob, b.Environment, s.now().Add(48*time.Hour), s.now())
		}
	}
	if err == nil {
		err = tx.Commit()
	}
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	c.Status(204)
}

func (s *Server) checkPushWorker(ctx context.Context) {
	for ctx.Err() == nil {
		err := s.deliverCheck(ctx)
		if err == nil {
			continue
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(5 * time.Second):
		}
	}
}

// Claim before doing network I/O. A crash after sending is ambiguous, so never replay it.
func (s *Server) deliverCheck(ctx context.Context) error {
	db := s.companionRuns.postgres.db
	now := s.now()
	if _, err := db.ExecContext(ctx, `UPDATE harness.companion_check_results SET push_state='unknown' WHERE push_state='sending' AND retry_at<=$1`, now); err != nil {
		return err
	}
	var d dailybrief.Delivery
	err := db.QueryRowContext(ctx, `WITH q AS (
 SELECT owner_id,id FROM harness.companion_check_results WHERE push_state='pending' AND retry_at<=$1
 ORDER BY retry_at FOR UPDATE SKIP LOCKED LIMIT 1)
 UPDATE harness.companion_check_results r SET push_state='sending',retry_at=$2 FROM q
 WHERE r.owner_id=q.owner_id AND r.id=q.id RETURNING r.owner_id,r.id::text,r.push_binding::text,r.occurred_at+interval '5 minutes'`, now, now.Add(time.Minute)).Scan(&d.OwnerID, &d.ID, &d.BindingID, &d.ExpiresAt)
	if err != nil {
		return err
	}
	var blob []byte
	err = db.QueryRowContext(ctx, `SELECT d.id::text,d.token_enc,d.environment,c.conversation_id::text,r.check_id::text FROM harness.companion_check_devices d
 JOIN harness.companion_check_results r ON r.owner_id=d.owner_id AND r.push_binding=d.binding
 JOIN harness.companion_checks c ON c.owner_id=r.owner_id AND c.id=r.check_id
 WHERE d.owner_id=$1 AND r.id=$2 AND d.binding=$3 AND d.expires_at>$4 AND NOT r.seen AND c.revision=r.revision+1 AND r.push_state='sending'`, d.OwnerID, d.ID, d.BindingID, now).Scan(&d.DeviceID, &blob, &d.Environment, &d.ConversationID, &d.CheckID)
	result := briefPushOutcome{state: dailybrief.DeliverySkipped}
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return err
	}
	if err == nil && now.Before(d.ExpiresAt) {
		token, e := s.crypto.Open(TokenAAD(d.OwnerID, "check-device/"+d.DeviceID), blob)
		if e != nil {
			return e
		}
		d.Token = string(token)
		result = s.checkPush(ctx, d)
	}
	if result.invalidToken {
		if _, err = db.ExecContext(ctx, `DELETE FROM harness.companion_check_devices WHERE owner_id=$1 AND binding=$2`, d.OwnerID, d.BindingID); err != nil {
			return err
		}
	}
	// The device that actually received the alert stays recorded even after
	// the binding is revoked or the token rotates.
	_, err = db.ExecContext(ctx, `UPDATE harness.companion_check_results SET push_state=$3,retry_at=$4,push_device=COALESCE($5,push_device) WHERE owner_id=$1 AND id=$2 AND push_state='sending'`, d.OwnerID, d.ID, result.state, s.now().Add(time.Minute), nullableDevice(d.DeviceID))
	return err
}
