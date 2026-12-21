package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
	"github.com/gin-gonic/gin"
)

type checkFeedback struct {
	Choice string `json:"choice"`
	Note   string `json:"note,omitempty"`
}
type checkExample struct {
	Mode      string `json:"mode,omitempty"`
	Stage     string `json:"stage,omitempty"`
	LocalTime string `json:"localTime,omitempty"`
	// CheckID and Goal name the task the traveler reacted to. A reaction
	// belongs to the goal it was given on, never to whichever check happens
	// to be running now.
	CheckID  string         `json:"checkId,omitempty"`
	Goal     string         `json:"goal,omitempty"`
	Feedback *checkFeedback `json:"feedback,omitempty"`
}

// The model sees the most recently edited reactions only. A long trip must not
// turn one wake-up into a transcript of every past reaction.
const checkExampleCap = 8

// exampleGoal labels a reaction with the task it was about instead of
// repeating the whole instruction.
func exampleGoal(goal string) string {
	goal = strings.TrimSpace(goal)
	if r := []rune(goal); len(r) > 120 {
		return string(r[:120]) + "…"
	}
	return goal
}

type checkHistory struct {
	ID       string         `json:"id"`
	Text     string         `json:"text"`
	At       time.Time      `json:"at"`
	Feedback *checkFeedback `json:"feedback,omitempty"`
}

func (s *Server) putCheckFeedback(c *gin.Context) {
	id := strings.ToLower(c.Param("id"))
	var b checkFeedback
	if !dailybrief.ValidID(id) || decodeStrict(c, &b, 4096) != nil || len([]rune(b.Note)) > 500 {
		c.AbortWithStatus(400)
		return
	}
	owner, _ := IdentityFrom(c)
	var blob []byte
	switch b.Choice {
	case "helpful", "bad_time", "less", "late", "done", "mute_today":
		b.Note = strings.TrimSpace(b.Note)
		raw, _ := json.Marshal(b)
		var err error
		blob, err = s.crypto.Seal(TokenAAD(owner.ID, "check-feedback/"+id), raw)
		if err != nil {
			dailyBriefError(c, err)
			return
		}
	case "clear":
	default:
		c.AbortWithStatus(400)
		return
	}
	ctx := c.Request.Context()
	tx, err := beginCompanionWrite(ctx, s.companionRuns.postgres, owner.ID)
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	defer tx.Rollback()
	res, err := tx.ExecContext(ctx, `UPDATE harness.companion_check_results SET feedback_enc=$3,feedback_at=$4 WHERE owner_id=$1 AND id=$2 AND outcome IN ('chat','notify') AND NOT local_reminder`, owner.ID, id, blob, s.now())
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	if n, _ := res.RowsAffected(); n != 1 {
		c.AbortWithStatus(404)
		return
	}
	if b.Choice == "mute_today" {
		// "Not today" is a promise the system keeps, not a hint to the model.
		if err = s.muteConversationChecks(ctx, tx, owner.ID, id); err != nil {
			dailyBriefError(c, err)
			return
		}
	}
	if b.Choice == "done" {
		// "Done" is a decision, not a hint: the errand this message was
		// about is over, so the task that keeps watching it stops.
		if err = s.retireCheckOfResult(ctx, tx, owner.ID, id); err != nil {
			dailyBriefError(c, err)
			return
		}
	}
	// Discard any in-flight inference that used an earlier preference.
	_, err = tx.ExecContext(ctx, `UPDATE harness.companion_checks c SET lease=NULL,leased_until=NULL FROM harness.companion_check_results r
 JOIN harness.companion_checks src ON src.id=r.check_id AND src.owner_id=r.owner_id
 WHERE r.owner_id=$1 AND r.id=$2 AND c.owner_id=r.owner_id AND c.conversation_id=src.conversation_id AND c.lease IS NOT NULL`, owner.ID, id)
	if err == nil {
		err = tx.Commit()
	}
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	c.Status(204)
}

// muteConversationChecks applies the traveler's "not today" to every
// discretionary check of the conversation that produced the message. A fixed
// reminder is the traveler's own promise and keeps its alert.
func (s *Server) muteConversationChecks(ctx context.Context, tx *sql.Tx, owner, resultID string) error {
	var conversation string
	err := tx.QueryRowContext(ctx, `SELECT c.conversation_id::text FROM harness.companion_check_results r
 JOIN harness.companion_checks c ON c.owner_id=r.owner_id AND c.id=r.check_id
 WHERE r.owner_id=$1 AND r.id=$2`, owner, resultID).Scan(&conversation)
	if err != nil {
		return err
	}
	rows, err := tx.QueryContext(ctx, `SELECT id::text,settings_enc FROM harness.companion_checks
 WHERE owner_id=$1 AND conversation_id=$2 FOR UPDATE`, owner, conversation)
	if err != nil {
		return err
	}
	type pending struct {
		id   string
		item checkState
	}
	var items []pending
	for rows.Next() {
		var id string
		var blob []byte
		if err = rows.Scan(&id, &blob); err != nil {
			rows.Close()
			return err
		}
		item, err := s.openCheck(owner, id, blob)
		if err != nil {
			rows.Close()
			return err
		}
		items = append(items, pending{id: id, item: item})
	}
	rows.Close()
	if err = rows.Err(); err != nil {
		return err
	}
	now := s.now()
	for _, p := range items {
		if p.item.Reminder {
			continue
		}
		loc, err := time.LoadLocation(p.item.Zone)
		if err != nil {
			return err
		}
		local := now.In(loc)
		until := time.Date(local.Year(), local.Month(), local.Day()+1, 0, 0, 0, 0, loc).UTC()
		item := p.item
		item.MutedUntil = &until
		item.Revision++
		blob, err := s.sealCheck(owner, item)
		if err != nil {
			return err
		}
		if _, err = tx.ExecContext(ctx, `UPDATE harness.companion_checks SET revision=revision+1,settings_enc=$1,lease=NULL,leased_until=NULL
 WHERE owner_id=$2 AND id=$3`, blob, owner, p.id); err != nil {
			return err
		}
	}
	return nil
}

// retireCheckOfResult applies the traveler's "done" to the one task that
// produced the message they reacted to. Only that task is retired: a fixed
// reminder is the traveler's own promise and keeps its alert, a task that is
// already retired or switched off is left exactly as it is, and no other task
// of the conversation is touched. It is reversible — reopening the task in
// the app brings it back — and it is announced in the conversation, so a
// task never disappears without a word.
func (s *Server) retireCheckOfResult(ctx context.Context, tx *sql.Tx, owner, resultID string) error {
	var checkID string
	var revision int64
	err := tx.QueryRowContext(ctx, `SELECT check_id::text,abs(revision) FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, owner, resultID).Scan(&checkID, &revision)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	var blob []byte
	err = tx.QueryRowContext(ctx, `SELECT settings_enc FROM harness.companion_checks WHERE owner_id=$1 AND id=$2 FOR UPDATE`, owner, checkID).Scan(&blob)
	if errors.Is(err, sql.ErrNoRows) {
		// The task is already gone; the reaction itself still stands.
		return nil
	}
	if err != nil {
		return err
	}
	item, err := s.openCheck(owner, checkID, blob)
	if err != nil {
		return err
	}
	if revision < item.GoalRevision || item.Reminder || item.Resolved != nil || !item.Enabled {
		return nil
	}
	now := s.now()
	before := item
	if err = applyCheckChangeToState(&item, checkGoalChange{ID: checkID, Action: checkActionResolve, Reason: "done"}, now); err != nil {
		return err
	}
	item.Revision++
	sealed, err := s.sealCheck(owner, item)
	if err != nil {
		return err
	}
	// Any decision still in flight for this task was made on the old goal,
	// and an alert still queued for it was decided on a task that is gone.
	res, err := tx.ExecContext(ctx, `UPDATE harness.companion_checks SET revision=revision+1,settings_enc=$1,due=$2,lease=NULL,leased_until=NULL
 WHERE owner_id=$3 AND id=$4`, sealed, item.Next, owner, checkID)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n != 1 {
		return dailybrief.ErrConflict
	}
	if note := checkChangeNote(item.Locale, before, item); note != "" {
		return s.appendCheckNoteTx(ctx, tx, owner, item, note, now.Add(time.Millisecond))
	}
	return nil
}

type unmuteChecksRequest struct {
	Conversation string `json:"conversation"`
}

// unmuteChecks takes back the traveler's own "not today" for one
// conversation. Only the mute is cleared: every task keeps its schedule, its
// state and its retirement, and an alert that was already withdrawn because
// of the mute is not replayed. A fixed reminder never keeps a mute: one left
// on it by an older build is cleared here, so the app never shows a button
// the server would ignore. A mute of a discretionary task that has already
// run out is left exactly as it is, so undoing nothing changes nothing. The revision moves with the state and the lease is
// dropped, so a decision still in flight on the old promise cannot be
// delivered afterwards.
func (s *Server) unmuteChecks(c *gin.Context) {
	var b unmuteChecksRequest
	if decodeStrict(c, &b, 1024) != nil {
		c.AbortWithStatus(400)
		return
	}
	b.Conversation = strings.ToLower(strings.TrimSpace(b.Conversation))
	if !dailybrief.ValidID(b.Conversation) {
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
	rows, err := tx.QueryContext(ctx, `SELECT id::text,revision,settings_enc FROM harness.companion_checks
 WHERE owner_id=$1 AND conversation_id=$2 FOR UPDATE`, owner.ID, b.Conversation)
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	type mutedCheck struct {
		id       string
		revision int64
		item     checkState
	}
	var items []mutedCheck
	for rows.Next() {
		var m mutedCheck
		var blob []byte
		if err = rows.Scan(&m.id, &m.revision, &blob); err != nil {
			rows.Close()
			dailyBriefError(c, err)
			return
		}
		if m.item, err = s.openCheck(owner.ID, m.id, blob); err != nil {
			rows.Close()
			dailyBriefError(c, err)
			return
		}
		items = append(items, m)
	}
	rows.Close()
	if err = rows.Err(); err != nil {
		dailyBriefError(c, err)
		return
	}
	now := s.now()
	for _, m := range items {
		if m.item.MutedUntil == nil {
			continue
		}
		if !m.item.Reminder && !m.item.MutedUntil.After(now) {
			// A mute that already ran out is left exactly as it is, so
			// undoing nothing changes nothing.
			continue
		}
		item := m.item
		item.MutedUntil = nil
		item.Revision++
		sealed, err := s.sealCheck(owner.ID, item)
		if err != nil {
			dailyBriefError(c, err)
			return
		}
		res, err := tx.ExecContext(ctx, `UPDATE harness.companion_checks SET revision=revision+1,settings_enc=$1,lease=NULL,leased_until=NULL
 WHERE owner_id=$2 AND id=$3 AND revision=$4`, sealed, owner.ID, m.id, m.revision)
		if err != nil {
			dailyBriefError(c, err)
			return
		}
		if n, _ := res.RowsAffected(); n != 1 {
			c.AbortWithStatus(409)
			return
		}
	}
	if err = tx.Commit(); err != nil {
		dailyBriefError(c, err)
		return
	}
	c.Status(204)
}

// The model sees the original timing and explicit reactions, never private past
// locations or message contents. The owner can still edit or clear every example.
func (s *Server) checkHistory(ctx context.Context, owner, conversation string, forModel bool) ([]checkHistory, []checkExample, error) {
	rows, err := s.companionRuns.postgres.db.QueryContext(ctx, `WITH history AS (
 SELECT c.conversation_id::text AS origin,r.id::text,r.check_id::text,r.occurred_at,r.context_enc,r.feedback_enc,r.feedback_at,
 CASE WHEN $3 THEN NULL ELSE m.text_enc END AS body,row_number() OVER (ORDER BY r.occurred_at DESC) AS pos
 FROM harness.companion_check_results r JOIN harness.companion_checks c ON c.owner_id=r.owner_id AND c.id=r.check_id
 JOIN harness.companion_messages m ON m.owner_id=c.owner_id AND m.conversation_id=c.conversation_id AND m.id=r.id
 WHERE r.owner_id=$1 AND ((NOT $3 AND $2='') OR c.conversation_id::text=$2) AND r.outcome IN ('chat','notify') AND NOT r.local_reminder AND (NOT $3 OR r.feedback_enc IS NOT NULL))
 SELECT origin,id,check_id,occurred_at,context_enc,feedback_enc,body FROM history WHERE pos<=10 OR feedback_enc IS NOT NULL
 ORDER BY CASE WHEN $3 THEN feedback_at ELSE occurred_at END DESC NULLS LAST
 LIMIT CASE WHEN $3 THEN $4::int ELSE NULL END`, owner, conversation, forModel, checkExampleCap)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	var history []checkHistory
	var examples []checkExample
	for rows.Next() {
		var h checkHistory
		var ex checkExample
		var checkID string
		var meta, fb, body []byte
		var origin string
		if err = rows.Scan(&origin, &h.ID, &checkID, &h.At, &meta, &fb, &body); err != nil {
			return nil, nil, err
		}
		if fb != nil {
			data, e := s.crypto.Open(TokenAAD(owner, "check-feedback/"+h.ID), fb)
			if e != nil {
				return nil, nil, e
			}
			if e = json.Unmarshal(data, &h.Feedback); e != nil {
				return nil, nil, e
			}
		}
		if forModel {
			if meta != nil {
				data, e := s.crypto.Open(TokenAAD(owner, "check-context/"+h.ID), meta)
				if e != nil {
					return nil, nil, e
				}
				if e = json.Unmarshal(data, &ex); e != nil {
					return nil, nil, e
				}
			}
			// The result row still knows which check produced the message when
			// the sealed context predates goal labels.
			ex.CheckID = checkID
			ex.Feedback = h.Feedback
			examples = append(examples, ex)
		} else {
			data, e := s.crypto.Open(companionMessageAAD(owner, origin, h.ID, "text"), body)
			if e != nil {
				return nil, nil, e
			}
			h.Text = string(data)
			history = append(history, h)
		}
	}
	return history, examples, rows.Err()
}
