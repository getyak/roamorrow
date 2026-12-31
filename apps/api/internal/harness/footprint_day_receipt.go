package harness

import (
	"context"
	"database/sql"
	"net/http"
	"time"

	"github.com/gin-gonic/gin"
)

const (
	footprintDayPending    = "pending"
	footprintDaySynced     = "synced"
	footprintDayReceiptAge = 7 * 24 * time.Hour
	footprintDayStateLimit = 64
)

type footprintDayReceipt struct {
	DeviceID   string `json:"device_id"`
	Date       string `json:"date"`
	TimeZone   string `json:"time_zone"`
	State      string `json:"state"`
	ObservedAt int64  `json:"observed_at_ms"`
}

// A receipt describes the reporting device's upload queue for one closed civil day.
func (s *Server) receiveFootprintDayReceipt(c *gin.Context) {
	var input footprintDayReceipt
	const invalid = "invalid footprint day receipt"
	if decodeStrict(c, &input, 2048) != nil || !footprintUUID.MatchString(input.DeviceID) ||
		(input.State != footprintDayPending && input.State != footprintDaySynced) {
		failJSON(c, http.StatusBadRequest, invalid)
		return
	}
	now := s.now().UTC()
	observed := time.UnixMilli(input.ObservedAt).UTC()
	start, end, err := (footprintDayQuery{Date: input.Date, TimeZone: input.TimeZone}).interval()
	if err != nil || end.After(now) || end.Before(now.Add(-footprintDayReceiptAge)) ||
		observed.Before(end) || observed.After(now.Add(10*time.Minute)) {
		failJSON(c, http.StatusBadRequest, invalid)
		return
	}
	db := s.footprintDB(c)
	if db == nil {
		return
	}
	owner, _ := IdentityFrom(c)
	ctx := c.Request.Context()
	const unavailable = "footprint day receipt unavailable"
	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, unavailable)
		return
	}
	defer tx.Rollback()
	if err := lockFootprintJournal(ctx, tx, owner.ID); err != nil {
		failJSON(c, http.StatusServiceUnavailable, unavailable)
		return
	}
	var deleting bool
	err = tx.QueryRowContext(ctx, `SELECT EXISTS (SELECT 1 FROM harness.account_deletion_requests
		WHERE user_id=$1)`, owner.ID).Scan(&deleting)
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, unavailable)
		return
	}
	if deleting {
		failJSON(c, http.StatusForbidden, unavailable)
		return
	}
	// Preserve when a state first reached the server. A newer observation of
	// the same state only advances its ordering watermark for late requests.
	_, err = tx.ExecContext(ctx, `WITH latest AS (
		SELECT state, observed_at, observed_through FROM harness.footprint_day_receipt_transitions
		WHERE user_id=$1 AND device_id=$2 AND day_start=$3 AND day_end=$4
		ORDER BY observed_at DESC LIMIT 1
	), heartbeat AS (
		UPDATE harness.footprint_day_receipt_transitions AS receipt SET observed_through=$6
		FROM latest WHERE receipt.user_id=$1 AND receipt.device_id=$2 AND receipt.day_start=$3 AND receipt.day_end=$4
		AND receipt.observed_at=latest.observed_at AND latest.state=$5 AND latest.observed_through<$6
	)
	INSERT INTO harness.footprint_day_receipt_transitions
		(user_id,device_id,day_start,day_end,state,observed_at,observed_through)
	SELECT $1,$2,$3,$4,$5,$6,$6
	WHERE NOT EXISTS (SELECT 1 FROM latest WHERE observed_through>=$6 OR state=$5)`,
		owner.ID, input.DeviceID, start, end, input.State, observed)
	if err == nil {
		_, err = tx.ExecContext(ctx, `DELETE FROM harness.footprint_day_receipt_transitions
			WHERE user_id=$1 AND (day_end<$2 OR (
				device_id=$3 AND day_start=$4 AND day_end=$5 AND observed_at IN (
					SELECT observed_at FROM harness.footprint_day_receipt_transitions
					WHERE user_id=$1 AND device_id=$3 AND day_start=$4 AND day_end=$5
					ORDER BY observed_at DESC OFFSET $6
				)
			))`, owner.ID, now.Add(-footprintDayReceiptAge), input.DeviceID, start, end, footprintDayStateLimit)
	}
	if err != nil || tx.Commit() != nil {
		failJSON(c, http.StatusServiceUnavailable, unavailable)
		return
	}
	c.Status(http.StatusNoContent)
}

type footprintReceiptReader interface {
	QueryRowContext(context.Context, string, ...any) *sql.Row
}

func queryFootprintDayReceipt(ctx context.Context, tx footprintReceiptReader, owner string, start, end, cutoff time.Time) (string, *time.Time, error) {
	var pending bool
	var received sql.NullTime
	err := tx.QueryRowContext(ctx, `SELECT COALESCE(bool_or(state='pending'), false), max(received_at)
		FROM (
			SELECT DISTINCT ON (device_id) state, received_at FROM harness.footprint_day_receipt_transitions
			WHERE user_id=$1 AND day_start=$2 AND day_end=$3 AND received_at<=$4
			ORDER BY device_id, observed_at DESC
		) AS applicable_transitions`,
		owner, start, end, cutoff).Scan(&pending, &received)
	if err != nil || !received.Valid {
		return "", nil, err
	}
	at := received.Time.UTC()
	if pending {
		return footprintDayPending, &at, nil
	}
	return footprintDaySynced, &at, nil
}
