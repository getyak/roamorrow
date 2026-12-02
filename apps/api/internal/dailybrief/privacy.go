package dailybrief

import (
	"context"
	"database/sql"
	"errors"
	"time"
)

type rowQuerier interface {
	QueryRowContext(context.Context, string, ...any) *sql.Row
}

func (s Store) FootprintEpoch(ctx context.Context, owner string) (int64, error) {
	epoch, closed, err := readPrivacy(ctx, s.DB, owner)
	if err == nil && closed {
		return 0, ErrStale
	}
	return epoch, err
}

func readPrivacy(ctx context.Context, query rowQuerier, owner string) (int64, bool, error) {
	var epoch int64
	var closed bool
	err := query.QueryRowContext(ctx, `SELECT footprint_epoch,account_closed
		FROM harness.daily_brief_privacy WHERE owner_id=$1`, owner).Scan(&epoch, &closed)
	if errors.Is(err, sql.ErrNoRows) {
		err = nil
	}
	return epoch, closed, err
}

func lockOwner(ctx context.Context, tx *sql.Tx, owner string) error {
	if owner == "" {
		return ErrInvalid
	}
	_, err := tx.ExecContext(ctx, "SELECT pg_advisory_xact_lock(hashtextextended($1, 2723))", owner)
	return err
}

func lockOpenOwner(ctx context.Context, tx *sql.Tx, owner string) error {
	return lockCurrentScope(ctx, tx, owner, false, 0)
}

func lockCurrentScope(ctx context.Context, tx *sql.Tx, owner string, footprints bool, observed int64) error {
	if err := lockOwner(ctx, tx, owner); err != nil {
		return err
	}
	epoch, closed, err := readPrivacy(ctx, tx, owner)
	if err == nil && (closed || footprints && observed != epoch) {
		return ErrStale
	}
	return err
}

func bumpPrivacy(ctx context.Context, tx *sql.Tx, owner string, closeAccount bool) error {
	if err := lockOwner(ctx, tx, owner); err != nil {
		return err
	}
	_, err := tx.ExecContext(ctx, `INSERT INTO harness.daily_brief_privacy AS p
		(owner_id,footprint_epoch,account_closed) VALUES($1,1,$2)
		ON CONFLICT(owner_id) DO UPDATE SET footprint_epoch=p.footprint_epoch+1,
			account_closed=p.account_closed OR excluded.account_closed`, owner, closeAccount)
	return err
}

// ClearFootprintDerived runs in the transaction that deletes the owner's
// footprints. Reports containing those inputs and courier intents are removed.
func ClearFootprintDerived(ctx context.Context, tx *sql.Tx, owner string, _ time.Time) error {
	if err := bumpPrivacy(ctx, tx, owner, false); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `UPDATE harness.daily_brief_schedules SET
		include_footprints=false,revision=revision+1
		WHERE owner_id=$1 AND include_footprints AND deleted_at IS NULL`, owner); err != nil {
		return err
	}
	if err := cancelSuperseded(ctx, tx, owner); err != nil {
		return err
	}
	_, err := tx.ExecContext(ctx, `DELETE FROM harness.daily_brief_reports
		WHERE owner_id=$1 AND include_footprints`, owner)
	return err
}

// ClearOwner fences new and in-flight work before removing stored results
// and device bindings as part of the existing account-deletion transaction.
func ClearOwner(ctx context.Context, tx *sql.Tx, owner string, now time.Time) error {
	if err := bumpPrivacy(ctx, tx, owner, true); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `UPDATE harness.daily_brief_schedules SET
		enabled=false,deleted_at=$2,next_run_at=NULL,revision=revision+1
		WHERE owner_id=$1 AND deleted_at IS NULL`, owner, now); err != nil {
		return err
	}
	if err := cancelSuperseded(ctx, tx, owner); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM harness.daily_brief_reports WHERE owner_id=$1", owner); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM harness.daily_brief_occurrences WHERE owner_id=$1", owner); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM harness.daily_brief_schedules WHERE owner_id=$1", owner); err != nil {
		return err
	}
	_, err := tx.ExecContext(ctx, "DELETE FROM harness.daily_brief_devices WHERE owner_id=$1", owner)
	return err
}
