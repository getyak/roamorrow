package travel

import (
	"context"
	"crypto/subtle"
	"database/sql"
	"encoding/json"
	"errors"
	"time"
)

type coordinationAgentGrant struct {
	Digest    [32]byte  `json:"digest"`
	ExpiresAt time.Time `json:"expiresAt"`
}

// SetCoordinationAgentGrant is the authenticated participant's explicit
// authority to let a connected Agent read this one coordination.
func (s *Service) SetCoordinationAgentGrant(ctx context.Context, owner, id string, digest [32]byte, deadline time.Time) (time.Time, error) {
	store, ok := s.store.(coordinationStore)
	if !ok {
		return time.Time{}, ErrUnavailable
	}
	updated, err := store.updateCoordination(ctx, owner, id, func(entry *coordination) error {
		if entry.Revoked || !s.now().Before(entry.ExpiresAt) || !s.now().Before(deadline) {
			return ErrProposalExpired
		}
		if entry.ExpiresAt.Before(deadline) {
			deadline = entry.ExpiresAt
		}
		entry.AgentGrants[entry.member(owner)] = coordinationAgentGrant{Digest: digest, ExpiresAt: deadline}
		return nil
	})
	if err != nil {
		return time.Time{}, err
	}
	return updated.AgentGrants[updated.member(owner)].ExpiresAt, nil
}

func (s *Service) RevokeCoordinationAgentGrant(ctx context.Context, owner, id string) error {
	store, ok := s.store.(coordinationStore)
	if !ok {
		return ErrUnavailable
	}
	_, err := store.updateCoordination(ctx, owner, id, func(entry *coordination) error {
		member := entry.member(owner)
		if !entry.AgentGrants[member].ExpiresAt.IsZero() {
			entry.AgentGrants[member] = coordinationAgentGrant{}
		}
		return nil
	})
	return err
}

func (entry coordination) allowsAgent(owner string, digest [32]byte, now time.Time) bool {
	if owner != entry.Owners[0] && owner != entry.Owners[1] {
		return false
	}
	grant := entry.AgentGrants[entry.member(owner)]
	return !entry.Revoked && now.Before(entry.ExpiresAt) &&
		now.Before(grant.ExpiresAt) && subtle.ConstantTimeCompare(grant.Digest[:], digest[:]) == 1
}

// CheckCoordinationAgentGrant is a cheap lease preflight. Release of a final
// response always rechecks the lease together with the delivery admission.
func (s *Service) CheckCoordinationAgentGrant(ctx context.Context, owner, id string, digest [32]byte) error {
	store, ok := s.store.(coordinationStore)
	if !ok {
		return ErrUnavailable
	}
	entry, err := store.readCoordination(ctx, owner, id)
	if err != nil || !entry.allowsAgent(owner, digest, s.now()) {
		return ErrPermissionRequired
	}
	return nil
}

// ReadCoordinationForAgent projects only already approved shared evidence and
// receipt states. It never calls the provider or starts a booking.
func (s *Service) ReadCoordinationForAgent(ctx context.Context, owner, id string, digest [32]byte) (CoordinationStatus, error) {
	store, ok := s.store.(coordinationStore)
	if !ok {
		return CoordinationStatus{}, ErrUnavailable
	}
	entry, err := store.readCoordination(ctx, owner, id)
	if err != nil || !entry.allowsAgent(owner, digest, s.now()) {
		return CoordinationStatus{}, ErrPermissionRequired
	}
	projected, err := s.projectCoordination(ctx, store, owner, entry)
	if err != nil {
		return CoordinationStatus{}, err
	}
	current, slotAuthorized, err := store.readCoordinationAgentAdmission(ctx, owner, id)
	if err != nil || !current.allowsAgent(owner, digest, s.now()) {
		return CoordinationStatus{}, ErrPermissionRequired
	}
	if current.Version != entry.Version {
		return CoordinationStatus{}, ErrVersionConflict
	}
	if projected.Slot != nil || projected.State == "no_slot" {
		if !slotAuthorized || current.state(s.now(), current.member(owner)) != projected.State {
			projected.Slot = nil
			projected.State = "refresh_required"
		}
	}
	projected.YourOperationID = ""
	return projected, nil
}

// Read the request and both current owner consents in one PostgreSQL snapshot.
// Separate owner lookups could otherwise observe different authorization
// instants and deliver a slot that was revoked during the second lookup.
func (s *PostgresStore) readCoordinationAgentAdmission(ctx context.Context, owner, id string) (entry coordination, authorized bool, err error) {
	err = s.coordinationTx(ctx, owner, func(tx *sql.Tx) error {
		var payload []byte
		err := tx.QueryRowContext(ctx, `SELECT c.payload, (
			SELECT count(*) FROM (VALUES
				(c.organizer_id, c.payload->'snapshots'->0->>'revision'),
				(c.participant_id, c.payload->'snapshots'->1->>'revision')
			) AS approved(user_id, revision)
			JOIN harness.profiles p ON p.user_id=approved.user_id
			JOIN harness.google_tokens g ON g.user_id=approved.user_id
			JOIN harness.user_generations u ON u.user_id=approved.user_id
			WHERE p.ai_context_consent AND u.generation=g.generation AND g.generation::text=approved.revision
				AND EXISTS (SELECT 1 FROM jsonb_array_elements_text(
				    CASE WHEN jsonb_typeof(g.scopes)='array' THEN g.scopes ELSE '[]'::jsonb END
				) AS selected(scope) WHERE lower(btrim(selected.scope))=lower($3))
			)=2
			FROM harness.calendar_coordination c WHERE c.id=$1 AND $2 IN (c.organizer_id,c.participant_id)
			AND NOT EXISTS (SELECT 1 FROM harness.account_deletion_requests WHERE user_id IN (c.organizer_id,c.participant_id))`,
			id, owner, "https://www.googleapis.com/auth/calendar.readonly").Scan(&payload, &authorized)
		if errors.Is(err, sql.ErrNoRows) {
			return ErrNotFound
		}
		if err != nil {
			return err
		}
		return json.Unmarshal(payload, &entry)
	})
	return entry, authorized, err
}
