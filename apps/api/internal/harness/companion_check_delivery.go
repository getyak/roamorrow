package harness

import (
	"context"
	"database/sql"
	"errors"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
	"github.com/gin-gonic/gin"
)

// Why an alert did or did not reach a device. "The companion stayed quiet"
// is an outcome, never one of these: every reason below means the check had
// something to say and the alert path either worked or could not.
const (
	checkPushQueued         = "queued"
	checkPushAccepted       = "accepted"
	checkPushNoDevice       = "no_device"
	checkPushLeaseExpired   = "lease_expired"
	checkPushRevoked        = "revoked"
	checkPushAlreadySeen    = "already_seen"
	checkPushSuperseded     = "superseded"
	checkPushStale          = "stale"
	checkPushNotAuthorized  = "not_authorized"
	checkPushMutedToday     = "muted_today"
	checkPushSenderDisabled = "sender_unavailable"
	checkPushTokenInvalid   = "token_invalid"
	checkPushRejected       = "rejected"
	checkPushUnknown        = "unknown"
)

// checkDeliveryReady is the account-level answer to "will an alert reach
// me": a live registration exists and this server can send.
const checkDeliveryReady = "ready"

// checkDeviceLease is how long one registration stays eligible. It is renewed
// by opening the app, never by outliving it: a lease that lapsed is reported,
// not silently extended.
const checkDeviceLease = 48 * time.Hour

// checkPushReason names the cause behind one APNs attempt.
func checkPushReason(o briefPushOutcome) string {
	switch o.state {
	case dailybrief.DeliveryAccepted:
		return checkPushAccepted
	case dailybrief.DeliveryPending:
		return checkPushQueued
	case dailybrief.DeliveryFailed:
		if o.invalidToken {
			return checkPushTokenInvalid
		}
		return checkPushRejected
	default:
		return checkPushUnknown
	}
}

// nullableStatus keeps "no APNs response" empty instead of storing a zero.
func nullableStatus(status int) any {
	if status == 0 {
		return nil
	}
	return status
}

// queueCheckPush picks the device this alert is for and records why when
// there is none. A lapsed lease is never reported as "no device": the
// traveler can renew it by opening the app.
func (s *Server) queueCheckPush(ctx context.Context, tx *sql.Tx, owner, result string, now time.Time) (string, error) {
	reason := checkPushSenderDisabled
	var binding, device string
	var live bool
	if s.checkPush != nil {
		err := tx.QueryRowContext(ctx, `SELECT binding::text,id::text,expires_at>$2
 FROM harness.companion_check_devices WHERE owner_id=$1 ORDER BY expires_at DESC LIMIT 1`, owner, now).Scan(&binding, &device, &live)
		switch {
		case errors.Is(err, sql.ErrNoRows):
			reason = checkPushNoDevice
		case err != nil:
			return "", err
		case !live:
			reason = checkPushLeaseExpired
		default:
			reason = checkPushQueued
		}
	}
	if reason != checkPushQueued {
		_, err := tx.ExecContext(ctx, `UPDATE harness.companion_check_results SET push_reason=$3 WHERE owner_id=$1 AND id=$2`, owner, result, reason)
		return reason, err
	}
	// The queued device is recorded now: the binding can disappear later.
	_, err := tx.ExecContext(ctx, `UPDATE harness.companion_check_results SET push_state='pending',push_reason=$3,push_binding=$4,push_device=$5,retry_at=$6
 WHERE owner_id=$1 AND id=$2`, owner, result, reason, binding, device, now)
	return reason, err
}

type checkDeliveryAttempt struct {
	At      time.Time `json:"at"`
	Outcome string    `json:"outcome"`
	Reason  string    `json:"reason"`
	Status  int       `json:"status,omitempty"`
}

// checkDeliveryState answers "will an alert reach me, and if not, why" from
// the server, so the app never has to guess from a local upload result.
type checkDeliveryState struct {
	State       string                `json:"state"`
	DeviceID    string                `json:"deviceId,omitempty"`
	Environment string                `json:"environment,omitempty"`
	ExpiresAt   *time.Time            `json:"expiresAt,omitempty"`
	LeaseHours  int                   `json:"leaseHours"`
	LastAlert   *checkDeliveryAttempt `json:"lastAlert,omitempty"`
}

func (s *Server) checkDeliveryStatus(c *gin.Context) {
	owner, _ := IdentityFrom(c)
	ctx := c.Request.Context()
	now := s.now()
	db := s.companionRuns.postgres.db
	out := checkDeliveryState{State: checkPushNoDevice, LeaseHours: int(checkDeviceLease / time.Hour)}
	var id, environment string
	var expires time.Time
	err := db.QueryRowContext(ctx, `SELECT id::text,environment,expires_at FROM harness.companion_check_devices
 WHERE owner_id=$1 ORDER BY expires_at DESC LIMIT 1`, owner.ID).Scan(&id, &environment, &expires)
	switch {
	case errors.Is(err, sql.ErrNoRows):
	case err != nil:
		dailyBriefError(c, err)
		return
	default:
		out.DeviceID, out.Environment, out.ExpiresAt = id, environment, &expires
		out.State = checkPushLeaseExpired
		if expires.After(now) {
			out.State = checkDeliveryReady
		}
	}
	if s.checkPush == nil {
		out.State = checkPushSenderDisabled
	}
	var attempt checkDeliveryAttempt
	var status sql.NullInt64
	err = db.QueryRowContext(ctx, `SELECT occurred_at,outcome,push_reason,COALESCE(push_status,0)
 FROM harness.companion_check_results WHERE owner_id=$1 AND push_reason<>'' ORDER BY occurred_at DESC LIMIT 1`, owner.ID).
		Scan(&attempt.At, &attempt.Outcome, &attempt.Reason, &status)
	switch {
	case errors.Is(err, sql.ErrNoRows):
	case err != nil:
		dailyBriefError(c, err)
		return
	default:
		attempt.Status = int(status.Int64)
		out.LastAlert = &attempt
	}
	c.JSON(200, out)
}
