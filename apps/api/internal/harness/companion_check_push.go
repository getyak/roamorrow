package harness

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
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
	// Owner locks alone do not serialize two accounts registering the same installation.
	if _, err = tx.ExecContext(ctx, "SELECT pg_advisory_xact_lock(hashtextextended($1, 2726))", id); err != nil {
		dailyBriefError(c, err)
		return
	}
	if !b.Enabled {
		// The app on this device no longer wants companion alerts, so no
		// account may keep a registration for it — including the account that
		// was signed in before, whose sign-out revoke may never have reached
		// the server.
		_, err = tx.ExecContext(ctx, `DELETE FROM harness.companion_check_devices WHERE id=$1`, id)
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
			// A device belongs to one account at a time. Signing out tries to
			// revoke the previous account's registration and that request can
			// fail; a device that now signs in as another account must stop
			// receiving the previous account's alerts, even when the APNs
			// token changed in between.
			_, err = tx.ExecContext(ctx, `DELETE FROM harness.companion_check_devices WHERE id=$1 AND owner_id<>$2`, id, owner.ID)
		}
		if err == nil {
			_, err = tx.ExecContext(ctx, `INSERT INTO harness.companion_check_devices AS d(owner_id,id,binding,token_hash,token_enc,environment,expires_at)
    VALUES($1,$2,gen_random_uuid(),$3,$4,$5,$6)
    ON CONFLICT(owner_id,id) DO UPDATE SET
      binding=CASE WHEN d.token_hash=excluded.token_hash AND d.environment=excluded.environment AND d.expires_at>$7 THEN d.binding ELSE excluded.binding END,
      token_hash=excluded.token_hash,token_enc=excluded.token_enc,environment=excluded.environment,expires_at=excluded.expires_at`, owner.ID, id, hash[:], blob, b.Environment, s.now().Add(checkDeviceLease), s.now())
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
	// A crash between claiming and answering leaves the alert ambiguous: it
	// may have reached the device. Never replay it, and say so.
	if _, err := db.ExecContext(ctx, `UPDATE harness.companion_check_results SET push_state='unknown',push_reason='unknown'
 WHERE push_state='sending' AND retry_at<=$1`, now); err != nil {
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
	var deviceID, environment sql.NullString
	var expiresAt sql.NullTime
	var blob, sealed []byte
	var seen, current bool
	// The join is deliberately not filtered by eligibility: a missing device
	// row, a lapsed lease, a message already read and a task edited since
	// are four different answers for the traveler, and "skipped" said nothing.
	err = db.QueryRowContext(ctx, `SELECT d.id::text,d.token_enc,d.environment,d.expires_at,
   c.conversation_id::text,r.check_id::text,r.seen,c.revision=r.revision+1,c.settings_enc
 FROM harness.companion_check_results r
 JOIN harness.companion_checks c ON c.owner_id=r.owner_id AND c.id=r.check_id
 LEFT JOIN harness.companion_check_devices d ON d.owner_id=r.owner_id AND d.binding=r.push_binding
 WHERE r.owner_id=$1 AND r.id=$2 AND r.push_state='sending'`, d.OwnerID, d.ID).
		Scan(&deviceID, &blob, &environment, &expiresAt, &d.ConversationID, &d.CheckID, &seen, &current, &sealed)
	if err != nil {
		return err
	}
	result := briefPushOutcome{state: dailybrief.DeliverySkipped}
	reason := checkPushRevoked
	switch {
	case !deviceID.Valid:
	case !expiresAt.Time.After(now):
		reason = checkPushLeaseExpired
	case seen:
		reason = checkPushAlreadySeen
	case !current:
		reason = checkPushSuperseded
		// A task that changed under a queued alert usually means the advice
		// is outdated. When the change was the traveler's own "not today",
		// "superseded" tells them nothing about why they were left alone.
		// An alert is only ever queued while the task was not muted, so a
		// mute that holds now was given after it was queued. A state that
		// cannot be opened keeps the plainer answer.
		if item, e := s.openCheck(d.OwnerID, d.CheckID, sealed); e == nil && !item.Reminder && item.MutedUntil != nil && item.MutedUntil.After(now) {
			reason = checkPushMutedToday
		}
	case !now.Before(d.ExpiresAt):
		reason = checkPushStale
	default:
		token, e := s.crypto.Open(TokenAAD(d.OwnerID, "check-device/"+deviceID.String), blob)
		if e != nil {
			return e
		}
		d.DeviceID, d.Environment, d.Token = deviceID.String, environment.String, string(token)
		result = s.checkPush(ctx, d)
		reason = checkPushReason(result)
	}
	if result.invalidToken {
		if _, err = db.ExecContext(ctx, `DELETE FROM harness.companion_check_devices WHERE owner_id=$1 AND binding=$2`, d.OwnerID, d.BindingID); err != nil {
			return err
		}
	}
	// The device that actually received the alert stays recorded even after
	// the binding is revoked or the token rotates.
	_, err = db.ExecContext(ctx, `UPDATE harness.companion_check_results SET push_state=$3,push_reason=$4,push_status=$5,retry_at=$6,push_device=COALESCE($7,push_device)
 WHERE owner_id=$1 AND id=$2 AND push_state='sending'`, d.OwnerID, d.ID, result.state, reason, nullableStatus(result.status), s.now().Add(time.Minute), nullableDevice(d.DeviceID))
	return err
}
