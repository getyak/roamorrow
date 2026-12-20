package dailybrief

import (
	"context"
	"database/sql"
	"encoding/hex"
	"errors"
	"strings"
	"time"
)

const (
	DeliveryPending  = "pending"
	DeliveryAccepted = "accepted"
	DeliveryUnknown  = "unknown"
	DeliveryFailed   = "failed"
	DeliverySkipped  = "skipped"
)

const (
	deviceLimit = 20
	deviceLease = 48 * time.Hour
)

type Delivery struct {
	ID          string
	OwnerID     string
	ReportID    string
	DeviceID    string
	BindingID   string
	Token       string
	Environment string
	ClaimToken  string
	Attempt     int
	ExpiresAt   time.Time
	// ConversationID carries the conversation a companion check message
	// belongs to, so a tap can continue that exact thread.
	ConversationID string
	// CheckID names the task that produced the message, so a tap can open
	// exactly that task for rescheduling.
	CheckID string
}

func (s Store) PutDevice(ctx context.Context, owner, id, token, environment string, enabled bool, now time.Time) error {
	if owner == "" || !ValidID(id) {
		return ErrInvalid
	}
	token = strings.ToLower(token)
	if enabled {
		_, err := hex.DecodeString(token)
		if err != nil || token == "" || len(token) > 1024 ||
			environment != "development" && environment != "production" {
			return ErrInvalid
		}
	}
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := lockOpenOwner(ctx, tx, owner); err != nil {
		return err
	}
	if !enabled {
		_, err := tx.ExecContext(ctx, "DELETE FROM harness.daily_brief_devices WHERE owner_id=$1 AND id=$2", owner, id)
		if err != nil {
			return err
		}
		return tx.Commit()
	}
	// A device belongs to one account at a time. Signing out tries to revoke
	// the previous account's registration and that request can fail; a device
	// that now signs in as another account must stop receiving the previous
	// account's briefs. The token-keyed cleanup below cannot see that when the
	// APNs token rotated in between, so the device id decides.
	if _, err := tx.ExecContext(ctx, "SELECT pg_advisory_xact_lock(hashtextextended($1, 2725))", id); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM harness.daily_brief_devices WHERE id=$1 AND owner_id<>$2", id, owner); err != nil {
		return err
	}
	// Same physical token can move to a new account. Race concurrent
	// registrations under a distinct token lock and keep only one binding.
	if _, err := tx.ExecContext(ctx, "SELECT pg_advisory_xact_lock(hashtextextended($1, 2724))", environment+":"+token); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `DELETE FROM harness.daily_brief_devices
		WHERE environment=$1 AND token=$2 AND id<>$3`, environment, token, id); err != nil {
		return err
	}
	var active int
	if err := tx.QueryRowContext(ctx, `SELECT count(*) FROM harness.daily_brief_devices
		WHERE owner_id=$1 AND id<>$2 AND enabled AND binding_expires_at>$3`, owner, id, now).Scan(&active); err != nil {
		return err
	}
	if active >= deviceLimit {
		return ErrConflict
	}
	// A continuous renewal keeps pending work eligible. Rebinding or
	// recovering an expired registration creates a new delivery identity.
	result, err := tx.ExecContext(ctx, `INSERT INTO harness.daily_brief_devices AS d
		(id,owner_id,token,environment,enabled,updated_at,binding_expires_at) VALUES($1,$2,$3,$4,true,$5,$6)
		ON CONFLICT(id) DO UPDATE SET owner_id=excluded.owner_id,token=excluded.token,
			environment=excluded.environment,enabled=true,updated_at=excluded.updated_at,
			binding_id=CASE WHEN d.owner_id=excluded.owner_id AND d.token=excluded.token
				AND d.environment=excluded.environment AND d.enabled AND d.binding_expires_at>excluded.updated_at
				THEN d.binding_id ELSE excluded.binding_id END,
			binding_expires_at=excluded.binding_expires_at
		WHERE d.owner_id=excluded.owner_id OR (d.token=excluded.token AND d.environment=excluded.environment)
			OR d.binding_expires_at<=excluded.updated_at`,
		id, owner, token, environment, now, now.Add(deviceLease))
	if err := requireAffected(result, err); err != nil {
		return err
	}
	return tx.Commit()
}

func (s Store) ClaimDelivery(ctx context.Context, now time.Time, lease time.Duration) (*Delivery, error) {
	if lease <= 0 || lease > LateWindow {
		return nil, ErrInvalid
	}
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, `UPDATE harness.daily_brief_outbox SET
		status='unknown',claim_token=NULL,lease_until=NULL WHERE status='sending' AND lease_until<=$1`, now); err != nil {
		return nil, err
	}
	if _, err := tx.ExecContext(ctx, `UPDATE harness.daily_brief_outbox b SET
		status='skipped',claim_token=NULL,lease_until=NULL WHERE b.status='pending' AND (
			b.expires_at<=$1 OR NOT EXISTS (
				SELECT 1 FROM harness.daily_brief_devices d
				WHERE d.id=b.device_id AND d.owner_id=b.owner_id AND d.enabled
					AND d.binding_id=b.device_binding_id AND d.binding_expires_at>$1
			)
		)`, now); err != nil {
		return nil, err
	}
	var delivery Delivery
	err = tx.QueryRowContext(ctx, `WITH eligible AS (
		SELECT b.id,d.token,d.environment,d.binding_id,d.binding_expires_at FROM harness.daily_brief_outbox b
		JOIN harness.daily_brief_devices d ON d.id=b.device_id AND d.owner_id=b.owner_id AND d.enabled
			AND d.binding_id=b.device_binding_id AND d.binding_expires_at>$1
		JOIN harness.daily_brief_reports r ON r.owner_id=b.owner_id AND r.id=b.report_id
		JOIN harness.daily_brief_schedules s ON s.owner_id=r.owner_id AND s.id=r.schedule_id
		WHERE b.status='pending' AND b.available_at<=$1 AND b.expires_at>$1
			AND s.enabled AND s.notify AND s.deleted_at IS NULL AND s.revision=b.schedule_revision
		ORDER BY b.available_at,b.id FOR UPDATE OF b SKIP LOCKED LIMIT 1
	) UPDATE harness.daily_brief_outbox b SET status='sending',
		claim_token=gen_random_uuid(),lease_until=LEAST($2,b.expires_at,eligible.binding_expires_at),attempt=b.attempt+1
	FROM eligible WHERE b.id=eligible.id RETURNING b.id::text,b.owner_id,b.report_id::text,b.device_id::text,
		eligible.binding_id::text,eligible.token,eligible.environment,b.claim_token::text,b.attempt,
		LEAST(b.expires_at,eligible.binding_expires_at)`,
		now, now.Add(lease)).Scan(&delivery.ID, &delivery.OwnerID, &delivery.ReportID,
		&delivery.DeviceID, &delivery.BindingID, &delivery.Token, &delivery.Environment,
		&delivery.ClaimToken, &delivery.Attempt, &delivery.ExpiresAt)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, tx.Commit()
	}
	if err != nil {
		return nil, err
	}
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	delivery.ExpiresAt = delivery.ExpiresAt.UTC()
	return &delivery, nil
}

func (s Store) DeliveryActive(ctx context.Context, delivery Delivery, now time.Time) (bool, error) {
	var active bool
	err := s.DB.QueryRowContext(ctx, `SELECT EXISTS (
		SELECT 1 FROM harness.daily_brief_outbox b
		JOIN harness.daily_brief_devices d ON d.id=b.device_id AND d.owner_id=b.owner_id AND d.enabled
			AND d.binding_id=b.device_binding_id AND d.binding_expires_at>$4
		JOIN harness.daily_brief_reports r ON r.owner_id=b.owner_id AND r.id=b.report_id
		JOIN harness.daily_brief_schedules s ON s.owner_id=r.owner_id AND s.id=r.schedule_id
		WHERE b.owner_id=$1 AND b.id=$2 AND b.claim_token=$3 AND b.lease_until>$4
			AND b.status='sending' AND d.binding_id=$5 AND d.token=$6 AND d.environment=$7
			AND s.enabled AND s.notify AND s.deleted_at IS NULL AND s.revision=b.schedule_revision
	)`, delivery.OwnerID, delivery.ID, delivery.ClaimToken, now, delivery.BindingID, delivery.Token, delivery.Environment).Scan(&active)
	return active, err
}

func (s Store) FinishDelivery(ctx context.Context, delivery Delivery, status string, now time.Time, retryAt *time.Time) error {
	available := now
	switch status {
	case DeliveryPending:
		if retryAt == nil || !retryAt.After(now) {
			return ErrInvalid
		}
		available = *retryAt
		if !available.Before(delivery.ExpiresAt) {
			status = DeliveryFailed
		}
	case DeliveryAccepted, DeliveryUnknown, DeliveryFailed, DeliverySkipped:
	default:
		return ErrInvalid
	}
	result, err := s.DB.ExecContext(ctx, `UPDATE harness.daily_brief_outbox b SET
		status=CASE WHEN $4='pending' AND NOT EXISTS (
			SELECT 1 FROM harness.daily_brief_devices d
			JOIN harness.daily_brief_reports r ON r.owner_id=d.owner_id AND r.id=b.report_id
			JOIN harness.daily_brief_schedules s ON s.owner_id=r.owner_id AND s.id=r.schedule_id
			WHERE d.id=b.device_id AND d.owner_id=b.owner_id AND d.enabled
				AND d.binding_id=b.device_binding_id AND d.binding_expires_at>$5
				AND s.enabled AND s.notify AND s.revision=b.schedule_revision
		) THEN 'skipped' ELSE $4 END,
		available_at=$5,claim_token=NULL,lease_until=NULL
		WHERE b.owner_id=$1 AND b.id=$2 AND b.claim_token=$3 AND b.status='sending'`,
		delivery.OwnerID, delivery.ID, delivery.ClaimToken, status, available)
	return requireAffected(result, err)
}

func (s Store) DisableDeviceToken(ctx context.Context, delivery Delivery, _ time.Time) error {
	_, err := s.DB.ExecContext(ctx, `DELETE FROM harness.daily_brief_devices
		WHERE owner_id=$1 AND id=$2 AND binding_id=$3 AND token=$4 AND environment=$5`,
		delivery.OwnerID, delivery.DeviceID, delivery.BindingID, delivery.Token, delivery.Environment)
	return err
}

func requireAffected(result sql.Result, err error) error {
	if err != nil {
		return err
	}
	count, err := result.RowsAffected()
	if err == nil && count == 0 {
		return ErrStale
	}
	return err
}
