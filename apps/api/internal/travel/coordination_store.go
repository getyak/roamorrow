package travel

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"sort"
	"time"
)

type coordinationStore interface {
	createCoordination(context.Context, string, coordination, time.Time) (coordination, error)
	readCoordination(context.Context, string, string) (coordination, error)
	readCoordinationAgentAdmission(context.Context, string, string) (coordination, bool, error)
	updateCoordination(context.Context, string, string, func(*coordination) error) (coordination, error)
	readCoordinationBooking(context.Context, string, string) (Proposal, Operation, error)
	withCoordinationDispatch(context.Context, [2]string, func() error) error
}

func (s *PostgresStore) coordinationTx(ctx context.Context, owner string, perform func(*sql.Tx) error) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, `SELECT set_config('app.travel_owner',$1,true)`, owner); err != nil {
		return err
	}
	if err := perform(tx); err != nil {
		return err
	}
	return tx.Commit()
}

func loadCoordination(ctx context.Context, tx *sql.Tx, owner, id string, lock bool) (coordination, error) {
	query := `SELECT payload FROM harness.calendar_coordination
		WHERE id=$1 AND $2 IN (organizer_id,participant_id)
		AND NOT EXISTS (SELECT 1 FROM harness.account_deletion_requests
			WHERE user_id IN (organizer_id,participant_id))`
	if lock {
		query += " FOR UPDATE"
	}
	var raw []byte
	var entry coordination
	err := tx.QueryRowContext(ctx, query, id, owner).Scan(&raw)
	if errors.Is(err, sql.ErrNoRows) {
		return entry, ErrNotFound
	}
	if err != nil {
		return entry, err
	}
	err = json.Unmarshal(raw, &entry)
	return entry, err
}

func (s *PostgresStore) createCoordination(ctx context.Context, owner string, entry coordination, now time.Time) (result coordination, err error) {
	err = s.coordinationTx(ctx, owner, func(tx *sql.Tx) error {
		// Retain expired IDs for retries briefly, but never retain a result past
		// its expiry in a response. Cleanup touches only expired proposals, and
		// is judged by the same clock that wrote expires_at: comparing against
		// the database clock would drop a live request whenever the two drift.
		if _, err := tx.ExecContext(ctx, `DELETE FROM harness.calendar_coordination WHERE expires_at < $1::timestamptz - interval '1 day'`, now.UTC()); err != nil {
			return err
		}
		raw, err := json.Marshal(entry)
		if err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, `INSERT INTO harness.calendar_coordination
			(id,organizer_id,participant_id,expires_at,payload)
			SELECT $1,$2,$3,$4,$5::jsonb WHERE NOT EXISTS
				(SELECT 1 FROM harness.account_deletion_requests WHERE user_id IN ($2,$3))
			ON CONFLICT(id) DO NOTHING`, entry.ID, owner, entry.Owners[1], entry.ExpiresAt, raw); err != nil {
			return err
		}
		result, err = loadCoordination(ctx, tx, owner, entry.ID, false)
		return err
	})
	return result, err
}

func (s *PostgresStore) readCoordination(ctx context.Context, owner, id string) (result coordination, err error) {
	err = s.coordinationTx(ctx, owner, func(tx *sql.Tx) error {
		var err error
		result, err = loadCoordination(ctx, tx, owner, id, false)
		return err
	})
	return result, err
}

func (s *PostgresStore) updateCoordination(ctx context.Context, owner, id string, update func(*coordination) error) (result coordination, err error) {
	err = s.coordinationTx(ctx, owner, func(tx *sql.Tx) error {
		var err error
		result, err = loadCoordination(ctx, tx, owner, id, true)
		if err != nil {
			return err
		}
		if err := update(&result); err != nil {
			return err
		}
		raw, err := json.Marshal(result)
		if err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx, `UPDATE harness.calendar_coordination SET payload=$2::jsonb WHERE id=$1`, id, raw)
		return err
	})
	return result, err
}

// DeleteCalendarCoordination removes both sides of a request when either
// participant requests deletion. The caller holds its deletion transaction.
func DeleteCalendarCoordination(ctx context.Context, tx *sql.Tx, owner string) error {
	if _, err := tx.ExecContext(ctx, `SELECT set_config('app.travel_owner',$1,true)`, owner); err != nil {
		return err
	}
	_, err := tx.ExecContext(ctx, `DELETE FROM harness.calendar_coordination WHERE $1 IN (organizer_id,participant_id)`, owner)
	return err
}

// This query accesses only the coordination's linked owner proposal and receipt.
func (s *PostgresStore) readCoordinationBooking(ctx context.Context, owner, proposalID string) (Proposal, Operation, error) {
	var proposal Proposal
	var operation Operation
	err := s.coordinationTx(ctx, owner, func(tx *sql.Tx) error {
		var intent, receipt []byte
		err := tx.QueryRowContext(ctx, `SELECT payload->'proposals'->$2::text,
			payload->'operations'->(payload->'proposals'->$2::text->>'operationId')
			FROM harness.travel_workspaces WHERE user_id=$1`, owner, proposalID).Scan(&intent, &receipt)
		if errors.Is(err, sql.ErrNoRows) {
			return ErrNotFound
		}
		if err != nil {
			return err
		}
		if len(intent) == 0 {
			return ErrNotFound
		}
		if err := json.Unmarshal(intent, &proposal); err != nil {
			return err
		}
		if len(receipt) == 0 {
			return nil
		}
		return json.Unmarshal(receipt, &operation)
	})
	return proposal, operation, err
}

// Serialize dispatches that share either participating account. A competing
// task returns a retryable conflict before it can validate stale availability.
func (s *PostgresStore) withCoordinationDispatch(ctx context.Context, owners [2]string, book func() error) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	sort.Strings(owners[:])
	for _, owner := range owners {
		var available bool
		if err := tx.QueryRowContext(ctx, `SELECT pg_try_advisory_xact_lock(hashtextextended($1,0))`,
			"calendar-coordination:"+owner).Scan(&available); err != nil {
			return err
		}
		if !available {
			return ErrVersionConflict
		}
	}
	return book()
}
