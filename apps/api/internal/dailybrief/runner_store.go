package dailybrief

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"time"
)

func (s Store) ClaimDue(ctx context.Context, now time.Time, lease time.Duration) (*Occurrence, error) {
	if lease <= 0 || lease > LateWindow {
		return nil, ErrInvalid
	}
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	for range 16 {
		owner, id, err := findDueSchedule(ctx, tx, now)
		if errors.Is(err, sql.ErrNoRows) {
			break
		}
		if err != nil {
			return nil, err
		}
		schedule, err := selectSchedule(ctx, tx, owner, id)
		if err != nil {
			return nil, err
		}
		occurrence, err := claimSchedule(ctx, tx, owner, schedule, now, lease)
		if err != nil {
			return nil, err
		}
		if occurrence != nil {
			if err := tx.Commit(); err != nil {
				return nil, err
			}
			return occurrence, nil
		}
	}
	return nil, tx.Commit()
}

func findDueSchedule(ctx context.Context, tx *sql.Tx, now time.Time) (owner, id string, err error) {
	err = tx.QueryRowContext(ctx, `SELECT s.owner_id,s.id::text FROM harness.daily_brief_schedules s
		WHERE s.enabled AND s.deleted_at IS NULL AND (s.next_run_at<=$1 OR EXISTS (
			SELECT 1 FROM harness.daily_brief_occurrences o WHERE o.owner_id=s.owner_id AND o.schedule_id=s.id
				AND o.schedule_revision=s.revision AND (
					(o.status='pending' AND (o.available_at<=$1 OR o.due_at<=$2)) OR
					(o.status='running' AND (o.lease_until<=$1 OR o.due_at<=$2))
				)
		)) ORDER BY s.next_run_at,s.id FOR UPDATE OF s SKIP LOCKED LIMIT 1`,
		now, now.Add(-LateWindow)).Scan(&owner, &id)
	return
}

func claimSchedule(ctx context.Context, tx *sql.Tx, owner string, schedule Schedule, now time.Time, lease time.Duration) (*Occurrence, error) {
	windowStart := now.Add(-LateWindow)
	_, err := tx.ExecContext(ctx, `UPDATE harness.daily_brief_occurrences SET
		status='missed',claim_token=NULL,lease_until=NULL WHERE owner_id=$1 AND schedule_id=$2
			AND status IN ('pending','running') AND due_at<=$3`, owner, schedule.ID, windowStart)
	if err != nil {
		return nil, err
	}
	if schedule.NextRunAt != nil && !schedule.NextRunAt.After(now) {
		next, err := enqueueDue(ctx, tx, owner, schedule, now, windowStart)
		if err != nil {
			return nil, err
		}
		schedule.NextRunAt = &next
	}
	occurrence := Occurrence{Schedule: schedule, OwnerID: owner}
	err = tx.QueryRowContext(ctx, `WITH due AS (
			SELECT local_date FROM harness.daily_brief_occurrences
			WHERE owner_id=$1 AND schedule_id=$2 AND schedule_revision=$3 AND due_at<=$4 AND due_at>$6
				AND ((status='pending' AND available_at<=$4) OR (status='running' AND lease_until<=$4))
			ORDER BY due_at LIMIT 1
		) UPDATE harness.daily_brief_occurrences o SET
			status='running',claim_token=gen_random_uuid(),lease_until=LEAST($5,o.due_at+interval '2 hours')
		FROM due WHERE o.owner_id=$1 AND o.schedule_id=$2 AND o.local_date=due.local_date
		RETURNING o.local_date::text,o.due_at,o.claim_token::text`,
		owner, schedule.ID, schedule.Revision, now, now.Add(lease), windowStart).
		Scan(&occurrence.LocalDate, &occurrence.DueAt, &occurrence.ClaimToken)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	occurrence.DueAt = occurrence.DueAt.UTC()
	if occurrence.IncludeFootprints {
		// Owner changes take their lock before locking schedules. Read the
		// epoch without locking here and fence it again at commit.
		occurrence.FootprintEpoch, _, err = readPrivacy(ctx, tx, owner)
		if err != nil {
			return nil, err
		}
	}
	return &occurrence, nil
}

func enqueueDue(ctx context.Context, tx *sql.Tx, owner string, schedule Schedule, now, windowStart time.Time) (time.Time, error) {
	location, err := loadLocation(schedule.TimeZone)
	if err != nil {
		return time.Time{}, err
	}
	due := *schedule.NextRunAt
	if !due.After(windowStart) {
		if err := insertOccurrence(ctx, tx, owner, schedule, due, location, "missed"); err != nil {
			return time.Time{}, err
		}
		due, err = NextRunAt(schedule.Settings, windowStart)
		if err != nil {
			return time.Time{}, err
		}
	}
	if !due.After(now) {
		if err := insertOccurrence(ctx, tx, owner, schedule, due, location, "pending"); err != nil {
			return time.Time{}, err
		}
	}
	next, err := NextRunAt(schedule.Settings, now)
	if err != nil {
		return time.Time{}, err
	}
	_, err = tx.ExecContext(ctx, `UPDATE harness.daily_brief_schedules SET next_run_at=$3
		WHERE owner_id=$1 AND id=$2`, owner, schedule.ID, next)
	return next, err
}

func insertOccurrence(ctx context.Context, tx *sql.Tx, owner string, schedule Schedule, due time.Time, location *time.Location, status string) error {
	_, err := tx.ExecContext(ctx, `INSERT INTO harness.daily_brief_occurrences AS o
		(owner_id,schedule_id,local_date,schedule_revision,due_at,available_at,status)
		VALUES($1,$2,$3,$4,$5,$5,$6)
		ON CONFLICT(owner_id,schedule_id,local_date) DO UPDATE SET
			schedule_revision=excluded.schedule_revision,due_at=excluded.due_at,
			available_at=excluded.available_at,status=excluded.status,claim_token=NULL,lease_until=NULL
		WHERE o.status IN ('canceled','missed') AND o.schedule_revision<>excluded.schedule_revision`,
		owner, schedule.ID, due.In(location).Format(time.DateOnly), schedule.Revision, due, status)
	return err
}

func (s Store) Complete(ctx context.Context, occurrence Occurrence, content json.RawMessage, now time.Time) (Report, error) {
	if !validContent(content) {
		return Report{}, ErrInvalid
	}
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return Report{}, err
	}
	defer tx.Rollback()
	if err := lockCurrentScope(ctx, tx, occurrence.OwnerID, occurrence.IncludeFootprints, occurrence.FootprintEpoch); err != nil {
		return Report{}, err
	}
	if err := lockClaim(ctx, tx, occurrence, now); err != nil {
		return Report{}, err
	}
	report, err := reportFrom(tx.QueryRowContext(ctx, `INSERT INTO harness.daily_brief_reports
			(owner_id,id,schedule_id,local_date,time_zone,destination,include_footprints,content,created_at)
		VALUES($1,gen_random_uuid(),$2,$3,$4,$5,$6,$7,$8) RETURNING `+reportFields,
		occurrence.OwnerID, occurrence.ID, occurrence.LocalDate, occurrence.TimeZone, occurrence.Destination,
		occurrence.IncludeFootprints, string(content), now))
	if err != nil {
		return Report{}, err
	}
	if occurrence.Notify {
		_, err = tx.ExecContext(ctx, `INSERT INTO harness.daily_brief_outbox
			(owner_id,report_id,device_id,device_binding_id,schedule_revision,status,available_at,expires_at)
			SELECT $1,$2,d.id,d.binding_id,$3,'pending',$4,$5 FROM harness.daily_brief_devices d
			WHERE d.owner_id=$1 AND d.enabled AND d.binding_expires_at>$4
			ORDER BY d.updated_at DESC,d.id LIMIT $6`,
			occurrence.OwnerID, report.ID, occurrence.Revision, now, occurrence.DueAt.Add(LateWindow), deviceLimit)
		if err != nil {
			return Report{}, err
		}
	}
	_, err = tx.ExecContext(ctx, `UPDATE harness.daily_brief_occurrences
		SET status='completed',claim_token=NULL,lease_until=NULL WHERE owner_id=$1 AND schedule_id=$2 AND local_date=$3`,
		occurrence.OwnerID, occurrence.ID, occurrence.LocalDate)
	if err != nil {
		return Report{}, err
	}
	return report, tx.Commit()
}

func (s Store) Retry(ctx context.Context, occurrence Occurrence, now, retryAt time.Time) error {
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := lockCurrentScope(ctx, tx, occurrence.OwnerID, occurrence.IncludeFootprints, occurrence.FootprintEpoch); err != nil {
		return err
	}
	if err := lockClaim(ctx, tx, occurrence, now); err != nil {
		return err
	}
	status := "pending"
	if !retryAt.Before(occurrence.DueAt.Add(LateWindow)) {
		status = "missed"
	}
	_, err = tx.ExecContext(ctx, `UPDATE harness.daily_brief_occurrences
		SET status=$4,available_at=$5,claim_token=NULL,lease_until=NULL
		WHERE owner_id=$1 AND schedule_id=$2 AND local_date=$3`,
		occurrence.OwnerID, occurrence.ID, occurrence.LocalDate, status, retryAt)
	if err != nil {
		return err
	}
	return tx.Commit()
}

func lockClaim(ctx context.Context, tx *sql.Tx, occurrence Occurrence, now time.Time) error {
	current, err := selectSchedule(ctx, tx, occurrence.OwnerID, occurrence.ID)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrStale
	}
	if err != nil {
		return err
	}
	if !current.Enabled || current.Revision != occurrence.Revision || current.Settings != occurrence.Settings {
		return ErrStale
	}
	var dueAt time.Time
	err = tx.QueryRowContext(ctx, `SELECT due_at FROM harness.daily_brief_occurrences
		WHERE owner_id=$1 AND schedule_id=$2 AND local_date=$3 AND schedule_revision=$4
			AND status='running' AND claim_token=$5 AND lease_until>$6 FOR UPDATE`,
		occurrence.OwnerID, occurrence.ID, occurrence.LocalDate, occurrence.Revision, occurrence.ClaimToken, now).Scan(&dueAt)
	if errors.Is(err, sql.ErrNoRows) || err == nil && !dueAt.Equal(occurrence.DueAt) {
		return ErrStale
	}
	return err
}
