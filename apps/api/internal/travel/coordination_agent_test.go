package travel

import (
	"context"
	"crypto/sha256"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestCoordinationAgentGrantIsOwnerBoundAndExpires(t *testing.T) {
	now := time.Date(2026, 12, 3, 0, 0, 0, 0, time.UTC)
	digest := sha256.Sum256([]byte("fixture-key"))
	entry := coordination{
		Owners: [2]string{"owner-a", "owner-b"}, ExpiresAt: now.Add(time.Hour),
		AgentGrants: [2]coordinationAgentGrant{{Digest: digest, ExpiresAt: now.Add(30 * time.Minute)}},
	}
	if !entry.allowsAgent("owner-a", digest, now) || entry.allowsAgent("owner-b", digest, now) ||
		entry.allowsAgent("owner-a", sha256.Sum256([]byte("other-credential")), now) {
		t.Fatal("grant did not enforce the connected account and credential")
	}
	if entry.allowsAgent("owner-a", digest, now.Add(30*time.Minute)) {
		t.Fatal("grant was still valid at its expiry instant")
	}
	entry.Revoked = true
	if entry.allowsAgent("owner-a", digest, now) {
		t.Fatal("revoked request still shared Agent status")
	}
}

func TestPostgresCoordinationAgentAdmissionRechecksBothOwnersAtomically(t *testing.T) {
	store := isolatedPostgres(t)
	for _, name := range []string{"0001_harness.sql", "0007_account_deletion_requests.sql", "0014_calendar_coordination.sql"} {
		ddl, err := os.ReadFile(filepath.Join("../../migrations/harness", name))
		if err != nil {
			t.Fatal(err)
		}
		if _, err := store.db.Exec(string(ddl)); err != nil {
			t.Fatal(err)
		}
	}
	ctx := t.Context()
	a, b := newID("owner_"), newID("owner_")
	now := time.Now().UTC().Truncate(time.Second)
	for _, owner := range []string{a, b} {
		for _, statement := range []string{
			`INSERT INTO harness.profiles(user_id,ai_context_consent) VALUES($1,true)`,
			`INSERT INTO harness.user_generations(user_id,generation) VALUES($1,1)`,
			`INSERT INTO harness.google_tokens(user_id,access_enc,refresh_enc,scopes,expires_at,generation)
			 VALUES($1,'fixture','fixture','["https://www.googleapis.com/auth/calendar.readonly"]',NOW()+interval '1 hour',1)`,
		} {
			if _, err := store.db.ExecContext(ctx, statement, owner); err != nil {
				t.Fatal(err)
			}
		}
	}
	digest := sha256.Sum256([]byte("fixture-agent"))
	start := now.Add(time.Hour)
	entry := coordination{
		ID: newID("calcoord_"), Owners: [2]string{a, b}, ExpiresAt: now.Add(time.Hour),
		Range:      CalendarRange{Start: start.Format(time.RFC3339), End: start.Add(time.Hour).Format(time.RFC3339), Timezone: "UTC"},
		Slot:       &BusyWindow{Start: start.Format(time.RFC3339), End: start.Add(30 * time.Minute).Format(time.RFC3339)},
		Calculated: true, Version: 1,
		Snapshots:   [2]coordinationSnapshot{{Revision: "1", CapturedAt: now}, {Revision: "1", CapturedAt: now}},
		AgentGrants: [2]coordinationAgentGrant{{Digest: digest, ExpiresAt: now.Add(15 * time.Minute)}},
	}
	if _, err := store.createCoordination(ctx, a, entry, now); err != nil {
		t.Fatal(err)
	}
	s := NewService(store)
	s.now = func() time.Time { return now }
	firstCheck := false
	s.SetCalendarCoordinationGrantCheck(func(ctx context.Context, owner, _ string) error {
		if owner == a {
			firstCheck = true
		} else if firstCheck {
			// A revokes during B's individual check. The request snapshot
			// and its Agent lease have not changed.
			if _, err := store.db.ExecContext(ctx, `UPDATE harness.profiles SET ai_context_consent=false WHERE user_id=$1`, a); err != nil {
				t.Fatal(err)
			}
		}
		return nil
	})
	result, err := s.ReadCoordinationForAgent(ctx, a, entry.ID, digest)
	if err != nil || result.Slot != nil || result.State != "refresh_required" {
		t.Fatalf("a slot crossed the final authorization fence: %+v %v", result, err)
	}
}
