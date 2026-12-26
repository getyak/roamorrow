package harness

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
	"github.com/gin-gonic/gin"
)

// A Live Activity outlives the process that started it. Once the app stops
// running, nothing local can move the island to a rescheduled time, or take it
// down when the traveler finishes the errand or says "not today". A pinned
// check therefore registers its own ActivityKit push token, and the server
// reconciles what the island shows with what the task says now.

// checkActivityHorizon mirrors the client rule: an activity is only worth
// showing while the task is close enough to act on.
const checkActivityHorizon = 8 * time.Hour

// appleReferenceEpoch is 2001-01-01T00:00:00Z in Unix seconds. Swift encodes
// Date as seconds from it, and a live-activity content-state is decoded by the
// system using the app's own Codable conformance — an ISO string would be
// dropped and the island would keep the old time.
const appleReferenceEpoch = 978307200

// checkActivityLease bounds how long one worker may hold an activity before
// another replica is allowed to reconcile it.
const checkActivityLease = time.Minute

// checkActivityRetryBackoff paces the retry after a push that could not be
// sent. The worker claims whatever is free and sleeps only when nothing is, so
// a failed push has to leave the binding unclaimable for a while: handing the
// claim straight back turns one unavailable provider into a loop of pushes.
const checkActivityRetryBackoff = time.Minute

type checkActivitySender func(context.Context, checkActivityDelivery) briefPushOutcome

type checkActivityDelivery struct {
	ActivityID  string
	Token       string
	Environment string
	Payload     []byte
	ExpiresAt   time.Time
}

// checkActivityState mirrors SoloCompassActivityState. Swift's synthesized
// decoder requires every non-optional key, so a remote update always carries
// the whole shape even though a pinned check only reads contextID, checkDate
// and checkReminder. Keep this in step with
// apps/ios/SoloCompass/Shared/SoloCompassActivityAttributes.swift —
// TestCheckActivityStateShape fails when a required key goes missing.
//
// The island's wording is deliberately not decided here: the widget localizes
// it from checkReminder, so no display copy lives in the server.
type checkActivityState struct {
	ContextID         string    `json:"contextID"`
	CheckDate         float64   `json:"checkDate"`
	CheckReminder     bool      `json:"checkReminder"`
	RouteTitle        string    `json:"routeTitle"`
	NextStopName      string    `json:"nextStopName"`
	NextStopMeta      string    `json:"nextStopMeta"`
	ETAText           string    `json:"etaText"`
	CurrentStopIndex  int       `json:"currentStopIndex"`
	TotalStops        int       `json:"totalStops"`
	MeetPointName     string    `json:"meetPointName"`
	GroupTitle        string    `json:"groupTitle"`
	MemberInitials    []string  `json:"memberInitials"`
	MemberSummary     string    `json:"memberSummary"`
	WaveformSamples   []float64 `json:"waveformSamples"`
	RecordingLocality string    `json:"recordingLocality"`
	CompileTitle      string    `json:"compileTitle"`
	CompileSubtitle   string    `json:"compileSubtitle"`
	CompileProgress   float64   `json:"compileProgress"`
	HintText          string    `json:"hintText"`
	HintAnchorName    string    `json:"hintAnchorName"`
	CapsulePreview    string    `json:"capsulePreview"`
	CapsuleAnchorName string    `json:"capsuleAnchorName"`
	OmenLine          string    `json:"omenLine"`
	OmenMicroTask     string    `json:"omenMicroTask"`
}

func newCheckActivityState(checkID string, due time.Time, reminder, wanted bool) checkActivityState {
	state := checkActivityState{
		ContextID:       "check-" + checkID,
		CheckReminder:   reminder,
		MemberInitials:  []string{},
		WaveformSamples: []float64{},
		CompileProgress: -1,
	}
	if wanted {
		state.CheckDate = float64(due.Unix() - appleReferenceEpoch)
	}
	return state
}

func checkActivityPayload(checkID string, due time.Time, reminder, wanted bool, now time.Time) []byte {
	aps := map[string]any{
		"timestamp":     now.Unix(),
		"content-state": newCheckActivityState(checkID, due, reminder, wanted),
	}
	if wanted {
		// The island stops pretending to be live once the moment has passed.
		aps["event"] = "update"
		aps["stale-date"] = due.Unix()
	} else {
		aps["event"] = "end"
		aps["dismissal-date"] = now.Unix()
	}
	payload, _ := json.Marshal(map[string]any{
		"aps": aps, "type": "companion_check_activity", "checkId": checkID,
	})
	return payload
}

// checkActivityWanted decides what the island should show for one pinned check.
// A deleted, disabled, retired, muted, already-due or far-off task must not
// keep a countdown on the traveler's lock screen.
func (s *Server) checkActivityWanted(ctx context.Context, owner, checkID string, now time.Time) (time.Time, bool, bool, error) {
	var blob []byte
	var due sql.NullTime
	err := s.companionRuns.postgres.db.QueryRowContext(ctx,
		`SELECT settings_enc,due FROM harness.companion_checks WHERE owner_id=$1 AND id=$2`, owner, checkID).Scan(&blob, &due)
	if errors.Is(err, sql.ErrNoRows) {
		return time.Time{}, false, false, nil
	}
	if err != nil {
		return time.Time{}, false, false, err
	}
	item, err := s.openCheck(owner, checkID, blob)
	if err != nil {
		// A task whose settings cannot be read cannot be verified, and an
		// unverifiable countdown is worse than none. Retrying would never
		// succeed, so take the island down instead of spinning.
		return time.Time{}, false, false, nil
	}
	if !item.Enabled || item.Resolved != nil || !due.Valid {
		return time.Time{}, false, false, nil
	}
	// "Not today" is the traveler's own word. A countdown that keeps ticking
	// toward a muted check is exactly the nagging they asked to stop. A fixed
	// reminder never carried that word, so a mute left on one by an older
	// build must not hide the countdown the traveler asked for.
	if !item.Reminder && item.MutedUntil != nil && item.MutedUntil.After(now) {
		return time.Time{}, false, false, nil
	}
	if !due.Time.After(now) || due.Time.Sub(now) > checkActivityHorizon {
		return time.Time{}, false, false, nil
	}
	return due.Time.UTC(), item.Reminder, true, nil
}

func (s *Server) putCheckActivity(c *gin.Context) {
	var b struct {
		ActivityID, CheckID, Token, Environment string
	}
	if decodeStrict(c, &b, 2048) != nil {
		c.AbortWithStatus(400)
		return
	}
	activityID := strings.ToLower(b.ActivityID)
	checkID := strings.ToLower(b.CheckID)
	token := strings.ToLower(b.Token)
	if !dailybrief.ValidID(activityID) || !dailybrief.ValidID(checkID) {
		c.AbortWithStatus(400)
		return
	}
	if _, err := hex.DecodeString(token); err != nil || token == "" || len(token) > 1024 || (b.Environment != "development" && b.Environment != "production") {
		c.AbortWithStatus(400)
		return
	}
	if s.checkActivityPush == nil {
		c.AbortWithStatus(503)
		return
	}
	owner, _ := IdentityFrom(c)
	ctx := c.Request.Context()
	var due sql.NullTime
	err := s.companionRuns.postgres.db.QueryRowContext(ctx,
		`SELECT due FROM harness.companion_checks WHERE owner_id=$1 AND id=$2`, owner.ID, checkID).Scan(&due)
	if errors.Is(err, sql.ErrNoRows) {
		c.AbortWithStatus(409)
		return
	}
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	blob, err := s.crypto.Seal(TokenAAD(owner.ID, "check-activity/"+activityID), []byte(token))
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	hash := sha256.Sum256([]byte(token))
	tx, err := beginCompanionWrite(ctx, s.companionRuns.postgres, owner.ID)
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	defer tx.Rollback()
	// A token cannot stay bound to two accounts, even across reinstalls.
	_, err = tx.ExecContext(ctx, `DELETE FROM harness.companion_check_activities WHERE token_hash=$1 AND (owner_id<>$2 OR activity_id<>$3)`, hash[:], owner.ID, activityID)
	if err == nil {
		// An activity lives on one device, and that device now belongs to this
		// account: the account that was signed in before must stop updating
		// its island, even when the activity token changed in between.
		_, err = tx.ExecContext(ctx, `DELETE FROM harness.companion_check_activities WHERE activity_id=$1 AND owner_id<>$2`, activityID, owner.ID)
	}
	if err == nil {
		// The device has just rendered this time itself, so record it as shown
		// and let the next real change be the first thing worth a push.
		_, err = tx.ExecContext(ctx, `INSERT INTO harness.companion_check_activities(owner_id,activity_id,check_id,token_hash,token_enc,environment,shown_due,ended,claimed_until,updated_at)
 VALUES($1,$2,$3,$4,$5,$6,$7,FALSE,NULL,$8)
 ON CONFLICT(owner_id,activity_id) DO UPDATE SET
   check_id=excluded.check_id,token_hash=excluded.token_hash,token_enc=excluded.token_enc,
   environment=excluded.environment,shown_due=excluded.shown_due,ended=FALSE,
   checked_revision=NULL,claim_id=NULL,claimed_until=NULL,updated_at=excluded.updated_at`,
			owner.ID, activityID, checkID, hash[:], blob, b.Environment, due, s.now())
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

func (s *Server) dropCheckActivity(c *gin.Context) {
	var b struct {
		ActivityID string
	}
	owner, _ := IdentityFrom(c)
	if decodeStrict(c, &b, 1024) != nil || !dailybrief.ValidID(strings.ToLower(b.ActivityID)) {
		c.AbortWithStatus(400)
		return
	}
	_, err := s.companionRuns.postgres.db.ExecContext(c.Request.Context(),
		`DELETE FROM harness.companion_check_activities WHERE owner_id=$1 AND activity_id=$2`, owner.ID, strings.ToLower(b.ActivityID))
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	c.Status(204)
}

func (s *Server) checkActivityWorker(ctx context.Context) {
	for ctx.Err() == nil {
		err := s.reconcileCheckActivity(ctx)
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

// reconcileCheckActivity moves one pinned island to what its task says now.
// It returns sql.ErrNoRows when nothing is waiting, which is what paces the
// worker.
func (s *Server) reconcileCheckActivity(ctx context.Context) error {
	db := s.companionRuns.postgres.db
	now := s.now()
	var owner, activityID, checkID, environment string
	var blob []byte
	var shownDue sql.NullTime
	// Do not immediately reclaim a stable binding. Revisit it when the
	// task changes (including a mute), disappears, or reaches its deadline.
	// Remember the revision from the claim, never a later read: a concurrent
	// edit must remain eligible even if APNs accepts the old projection.
	var revision sql.NullInt64
	var claim string
	err := db.QueryRowContext(ctx, `WITH q AS (
 SELECT a.owner_id,a.activity_id,c.revision FROM harness.companion_check_activities a
 LEFT JOIN harness.companion_checks c ON c.owner_id=a.owner_id AND c.id=a.check_id
 WHERE NOT a.ended AND (a.claimed_until IS NULL OR a.claimed_until<=$1)
 AND (c.due IS NULL OR c.due<=$1 OR c.due IS DISTINCT FROM a.shown_due
      OR c.revision IS DISTINCT FROM a.checked_revision)
 ORDER BY a.updated_at,a.activity_id FOR UPDATE OF a SKIP LOCKED LIMIT 1)
 UPDATE harness.companion_check_activities a SET claimed_until=$2, claim_id=gen_random_uuid() FROM q
 WHERE a.owner_id=q.owner_id AND a.activity_id=q.activity_id
 RETURNING a.owner_id,a.activity_id::text,a.check_id::text,a.token_enc,a.environment,a.shown_due,q.revision,a.claim_id::text`,
		now, now.Add(checkActivityLease)).Scan(&owner, &activityID, &checkID, &blob, &environment, &shownDue, &revision, &claim)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			// An ended binding only exists to prove the island was told to
			// stop; keep it a day for the audit trail, then forget it.
			_, _ = db.ExecContext(ctx, `DELETE FROM harness.companion_check_activities WHERE ended AND updated_at<$1`, now.Add(-24*time.Hour))
		}
		return err
	}
	release := func() error {
		_, err := db.ExecContext(ctx, `UPDATE harness.companion_check_activities SET claimed_until=NULL,claim_id=NULL WHERE owner_id=$1 AND activity_id=$2 AND claim_id=$3`, owner, activityID, claim)
		return err
	}
	due, reminder, wanted, err := s.checkActivityWanted(ctx, owner, checkID, now)
	if err != nil {
		_ = release()
		return err
	}
	if wanted && shownDue.Valid && shownDue.Time.Equal(due) {
		// Nothing changed. The island already shows this; a push would only
		// cost the traveler battery.
		_, err = db.ExecContext(ctx, `UPDATE harness.companion_check_activities SET checked_revision=$3,claimed_until=NULL,claim_id=NULL WHERE owner_id=$1 AND activity_id=$2 AND claim_id=$4`, owner, activityID, revision, claim)
		return err
	}
	token, err := s.crypto.Open(TokenAAD(owner, "check-activity/"+activityID), blob)
	if err != nil {
		_ = release()
		return err
	}
	outcome := s.checkActivityPush(ctx, checkActivityDelivery{
		ActivityID: activityID, Token: string(token), Environment: environment,
		Payload:   checkActivityPayload(checkID, due, reminder, wanted, now),
		ExpiresAt: now.Add(checkActivityHorizon),
	})
	switch outcome.state {
	case dailybrief.DeliveryAccepted:
	case dailybrief.DeliveryPending, dailybrief.DeliveryUnknown:
		// Both an update and an end are idempotent, so retrying is safe — but
		// not at once, and not in a loop. Nothing was told to the island, so
		// the binding keeps what it should show; holding the claim for a
		// minute paces the next attempt without losing it.
		_, err = db.ExecContext(ctx, `UPDATE harness.companion_check_activities SET claimed_until=$3,claim_id=NULL WHERE owner_id=$1 AND activity_id=$2 AND claim_id=$4`, owner, activityID, now.Add(checkActivityRetryBackoff), claim)
		return err
	default:
		// The token is dead or the payload is unacceptable. Keeping the
		// binding would retry forever; the app re-registers when it next runs.
		_, err = db.ExecContext(ctx, `DELETE FROM harness.companion_check_activities WHERE owner_id=$1 AND activity_id=$2 AND claim_id=$3`, owner, activityID, claim)
		return err
	}
	if !wanted {
		_, err = db.ExecContext(ctx, `UPDATE harness.companion_check_activities SET ended=TRUE,claimed_until=NULL,claim_id=NULL,updated_at=$3 WHERE owner_id=$1 AND activity_id=$2 AND claim_id=$4`, owner, activityID, now, claim)
		return err
	}
	_, err = db.ExecContext(ctx, `UPDATE harness.companion_check_activities SET shown_due=$3,claimed_until=NULL,claim_id=NULL,updated_at=$4,checked_revision=$5 WHERE owner_id=$1 AND activity_id=$2 AND claim_id=$6`, owner, activityID, due, now, revision, claim)
	return err
}
