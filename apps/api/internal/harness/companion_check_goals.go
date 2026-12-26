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

// A wake-up may discover that the traveler already changed the plan in chat.
// Discretionary checks are the agent's own follow-ups, so it may retire or
// rewrite them. A fixed reminder is an explicit promise and stays untouched.
const (
	checkActionUpdateGoal = "update_goal"
	checkActionResolve    = "resolve"
	checkActionReopen     = "reopen"
)

var errCheckNotFound = errors.New("harness: companion check not found")

// checkGoalChange is one edit the model proposed for a discretionary check.
// Revision is the version the model read from list_schedules: an edit made
// against an older version is refused, so a change the traveler just made is
// never overwritten by a decision taken on what it looked like before.
type checkGoalChange struct {
	ID       string `json:"id"`
	Action   string `json:"action"`
	Goal     string `json:"goal,omitempty"`
	Reason   string `json:"reason,omitempty"`
	Revision *int64 `json:"revision"`
}

// checkTraceEntry is the auditable record of one tool call inside a wake-up.
// It keeps the tool, its outcome and a short sanitized detail, never the
// model's private reasoning and never the traveler's message text.
type checkTraceEntry struct {
	Name   string `json:"name"`
	Status string `json:"status"`
	Detail string `json:"detail,omitempty"`
}

// checkRunContext is the state of one wake-up: which check is running, which
// conversation it belongs to, the edits staged for itself and the tool trace.
type checkRunContext struct {
	currentID    string
	conversation string
	// revision is the version of the running check this wake-up was claimed
	// for. Its decision is fenced on it, so a task that changed under the
	// wake-up loses the whole wake-up, not just one edit.
	revision int64
	lease    string
	staged   []checkGoalChange
	trace    []checkTraceEntry
}

func (r *checkRunContext) note(name, status, detail string) {
	if r == nil {
		return
	}
	// Bounded by characters, not bytes: a byte-length check on multi-byte
	// text would slice past the end of the rune slice and panic.
	if runes := []rune(detail); len(runes) > 160 {
		detail = string(runes[:160])
	}
	r.trace = append(r.trace, checkTraceEntry{Name: name, Status: status, Detail: detail})
}

func validCheckChange(c checkGoalChange) bool {
	if !dailybrief.ValidID(c.ID) || c.Revision == nil || *c.Revision < 0 {
		return false
	}
	switch c.Action {
	case checkActionUpdateGoal:
		goal := strings.TrimSpace(c.Goal)
		return goal != "" && len([]rune(goal)) <= 1200 && len([]rune(c.Reason)) <= 200
	case checkActionResolve, checkActionReopen:
		return len([]rune(c.Reason)) <= 200
	default:
		return false
	}
}

// applyCheckChange rewrites one discretionary check and returns the stored
// state read back from the database. With announce, the traveler is told in
// the same transaction: a change the agent made on its own must never be
// something they discover later by noticing a task is gone.
func (s *Server) applyCheckChange(ctx context.Context, owner, conversation string, change checkGoalChange, announce bool) (checkState, error) {
	return s.applyCheckChangeFromRun(ctx, owner, conversation, change, announce, nil)
}

func (s *Server) applyCheckChangeFromRun(ctx context.Context, owner, conversation string, change checkGoalChange, announce bool, run *checkRunContext) (checkState, error) {
	now := s.now()
	tx, err := beginCompanionWrite(ctx, s.companionRuns.postgres, owner)
	if err != nil {
		return checkState{}, err
	}
	defer tx.Rollback()
	// A sibling edit commits before the final decision. Lock and verify
	// the initiating claim here too, including same-revision lease takeovers.
	if run != nil && run.currentID != "" {
		var ok bool
		err := tx.QueryRowContext(ctx, `SELECT TRUE FROM harness.companion_checks
            WHERE owner_id=$1 AND id=$2 AND conversation_id=$3 AND revision=$4 AND lease=$5 AND leased_until>$6 FOR UPDATE`,
			owner, run.currentID, conversation, run.revision, run.lease, s.now()).Scan(&ok)
		if errors.Is(err, sql.ErrNoRows) {
			return checkState{}, dailybrief.ErrStale
		}
		if err != nil {
			return checkState{}, err
		}
	}
	var id string
	var blob []byte
	err = tx.QueryRowContext(ctx, `SELECT id::text,settings_enc FROM harness.companion_checks
 WHERE owner_id=$1 AND id=$2 FOR UPDATE`, owner, change.ID).Scan(&id, &blob)
	if errors.Is(err, sql.ErrNoRows) {
		return checkState{}, errCheckNotFound
	}
	if err != nil {
		return checkState{}, err
	}
	item, err := s.openCheck(owner, id, blob)
	if err != nil {
		return checkState{}, err
	}
	// One conversation's plan never reaches into another conversation's
	// tasks. Asked first, so no answer reveals that a task exists elsewhere.
	if conversation == "" || !strings.EqualFold(item.Conversation, conversation) {
		return checkState{}, errCheckNotFound
	}
	if item.Reminder {
		return checkState{}, errCheckFixed
	}
	// The traveler may have edited this task since the model read it. A
	// change decided on an older version is refused, not applied on top.
	if change.Revision == nil || item.Revision != *change.Revision {
		return checkState{}, errCheckStale
	}
	before := item
	if err = applyCheckChangeToState(&item, change, now); err != nil {
		return checkState{}, err
	}
	item.Revision++
	sealed, err := s.sealCheck(owner, item)
	if err != nil {
		return checkState{}, err
	}
	// Any in-flight decision for this check was made on the old goal.
	res, err := tx.ExecContext(ctx, `UPDATE harness.companion_checks SET revision=revision+1,settings_enc=$1,due=$2,lease=NULL,leased_until=NULL
 WHERE owner_id=$3 AND id=$4`, sealed, item.Next, owner, id)
	if err != nil {
		return checkState{}, err
	}
	if n, _ := res.RowsAffected(); n != 1 {
		return checkState{}, dailybrief.ErrConflict
	}
	if announce {
		if note := checkChangeNote(item.Locale, before, item); note != "" {
			if err = s.appendCheckNoteTx(ctx, tx, owner, item, note, now.Add(time.Millisecond)); err != nil {
				return checkState{}, err
			}
		}
	}
	if err = tx.Commit(); err != nil {
		return checkState{}, err
	}
	return s.readCheck(ctx, owner, id)
}

// checkChangeNote is the one sentence the traveler reads when the agent
// itself changed one of their tasks. It says what changed and what they can
// do about it, and guesses nothing about why: the model's reason stays in
// the audit record, where it can be read without being believed.
func checkChangeNote(locale string, before, after checkState) string {
	retired := before.Resolved == nil && after.Resolved != nil
	reopened := before.Resolved != nil && after.Resolved == nil
	rewritten := before.Goal != after.Goal
	if !retired && !reopened && !rewritten {
		return ""
	}
	if strings.HasPrefix(strings.ToLower(locale), "zh") {
		switch {
		case retired:
			return "我停掉了「" + before.Goal + "」这项检查，不再自动检查。如果不对，可以在任务里重新开启。"
		case reopened && rewritten:
			return "我重新开启了「" + before.Goal + "」这项检查，并把内容改成了「" + after.Goal + "」。如果不对，可以在任务里改回来。"
		case reopened:
			return "我重新开启了「" + after.Goal + "」这项检查。如果不对，可以在任务里停掉。"
		default:
			return "我把「" + before.Goal + "」这项检查改成了「" + after.Goal + "」。如果不对，可以在任务里改回来。"
		}
	}
	switch {
	case retired:
		return "I stopped the check \"" + before.Goal + "\" and will not run it automatically. You can turn it back on in your tasks."
	case reopened && rewritten:
		return "I turned the check \"" + before.Goal + "\" back on and changed it to \"" + after.Goal + "\". You can change it back in your tasks."
	case reopened:
		return "I turned the check \"" + after.Goal + "\" back on. You can stop it in your tasks."
	default:
		return "I changed the check \"" + before.Goal + "\" to \"" + after.Goal + "\". You can change it back in your tasks."
	}
}

// appendCheckNoteTx writes that sentence into the conversation together with
// the change it describes, so a crash can never leave a task changed in
// silence. It is a note, never an alert: nothing is queued for a device. Its
// instant is a hair after the change, so it never sorts before the message
// that came with the same wake-up.
func (s *Server) appendCheckNoteTx(ctx context.Context, tx *sql.Tx, owner string, item checkState, text string, at time.Time) error {
	id, err := newCompanionEventID()
	if err != nil {
		return err
	}
	if err = s.companionRuns.appendMessageTx(ctx, tx, owner, item.Conversation, id, "assistant", text, nil, at); err != nil {
		return err
	}
	// Results are unique per (owner, check, revision). The next run
	// consumes the new positive revision, so reserve its negative for the
	// accompanying note. Notes never participate in push eligibility.
	_, err = tx.ExecContext(ctx, `INSERT INTO harness.companion_check_results(owner_id,check_id,id,revision,occurred_at,outcome,seen,local_reminder,context_enc,trace_enc,runtime,push_reason)
 VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12)`, owner, item.ID, id, -item.Revision, at, "chat", false, item.Reminder, nil, nil, s.cfg.CompanionRuntime, "")
	return err
}

var errCheckFixed = errors.New("harness: a fixed reminder cannot be changed by the model")

// errCheckStale means the task changed after the model read it.
var errCheckStale = errors.New("harness: the check changed since it was read")

// applyCheckChangeToState mutates one loaded check state in memory. It is
// shared by the immediate sibling path and by the staged path that is
// committed together with the wake-up's own decision.
func applyCheckChangeToState(item *checkState, change checkGoalChange, now time.Time) error {
	switch change.Action {
	case checkActionUpdateGoal:
		if strings.TrimSpace(change.Goal) != item.Goal {
			item.ModelGoal = true
			item.GoalRevision = item.Revision + 1
		}
		item.Goal = strings.TrimSpace(change.Goal)
		if item.Resolved != nil {
			// A rewrite of a retired check is a reopen with a new goal.
			item.Resolved, item.Resolution = nil, ""
			item.Enabled = true
			next, err := item.checkRule.first(now)
			if err != nil {
				return err
			}
			item.Next, item.Base = next, next
		}
	case checkActionResolve:
		item.Enabled = false
		item.Next, item.Base = nil, nil
		item.Waiting = false
		resolved := now.UTC()
		item.Resolved = &resolved
		item.Resolution = strings.TrimSpace(change.Reason)
	case checkActionReopen:
		if item.Resolved == nil && item.Enabled {
			return nil
		}
		item.GoalRevision = item.Revision + 1
		item.Resolved, item.Resolution = nil, ""
		item.Enabled = true
		next, err := item.checkRule.first(now)
		if err != nil {
			return err
		}
		item.Next, item.Base = next, next
	default:
		return errInvalidArgs
	}
	return nil
}

// readCheck loads one stored check of this owner.
func (s *Server) readCheck(ctx context.Context, owner, id string) (checkState, error) {
	var blob []byte
	err := s.companionRuns.postgres.db.QueryRowContext(ctx, `SELECT settings_enc FROM harness.companion_checks WHERE owner_id=$1 AND id=$2`, owner, id).Scan(&blob)
	if errors.Is(err, sql.ErrNoRows) {
		return checkState{}, errCheckNotFound
	}
	if err != nil {
		return checkState{}, err
	}
	return s.openCheck(owner, id, blob)
}

func checkSummary(v checkState) gin.H {
	out := gin.H{"id": v.ID, "revision": v.Revision, "goal": v.Goal, "enabled": v.Enabled, "next": v.Next, "fixedReminder": v.Reminder}
	if v.Resolved != nil {
		out["resolved"] = v.Resolved
		out["resolution"] = v.Resolution
	}
	return out
}

var checkManageTool = &toolDef{
	name:        "manage_check",
	description: "Retire, reopen or rewrite a discretionary companion check in this conversation when the traveler's own words changed the plan. Use it when the goal is already done, no longer true, or now needs different facts. Never use it for a fixed reminder: report that instead. Pass the revision you read from list_schedules; if the answer is stale, read list_schedules again and retry with the current revision. Read the returned state as the stored result.",
	inputSchema: map[string]any{
		"type":                 "object",
		"required":             []string{"id", "action", "revision"},
		"additionalProperties": false,
		"properties": map[string]any{
			"id":       map[string]any{"type": "string", "format": "uuid", "description": "Check id from list_schedules."},
			"action":   map[string]any{"type": "string", "enum": []string{checkActionUpdateGoal, checkActionResolve, checkActionReopen}},
			"goal":     map[string]any{"type": "string", "maxLength": 1200, "description": "New self-contained goal. Required for update_goal."},
			"reason":   map[string]any{"type": "string", "maxLength": 200, "description": "Short auditable reason, for example the traveler's own words."},
			"revision": map[string]any{"type": "integer", "minimum": 0, "description": "The revision of this check from list_schedules."},
		},
	},
	run: func(ctx context.Context, e *toolEnv, raw json.RawMessage) (ToolResult, error) {
		run := e.check
		if run == nil {
			return toolErr("unavailable"), nil
		}
		var change checkGoalChange
		if err := decodeToolArgs(raw, &change); err != nil || !validCheckChange(change) {
			// One malformed call costs a round, never the whole wake-up.
			run.note("manage_check", "error", "invalid_arguments")
			return invalidCheckChangeResult(), nil
		}
		change.ID = strings.ToLower(change.ID)
		if change.ID == run.currentID {
			// The task this wake-up was claimed for may have changed under it.
			// Its decision is fenced on the version it was claimed for, so
			// nothing from this wake-up will be delivered: say so instead of
			// inviting a retry that can never succeed.
			current, err := e.s.readCheck(ctx, e.ident.ID, run.currentID)
			if errors.Is(err, errCheckNotFound) || (err == nil && current.Revision != run.revision) {
				run.note("manage_check", "error", "changed")
				return changedCheckResult(), nil
			}
			if err != nil {
				run.note("manage_check", "error", "unavailable")
				return toolErr("store_unavailable"), nil
			}
			if *change.Revision != current.Revision {
				run.note("manage_check", "error", "stale")
				return staleCheckResult(), nil
			}
			run.staged = append(run.staged, change)
			run.note("manage_check", "staged", change.Action)
			return toolOK(gin.H{"staged": true, "id": change.ID, "action": change.Action,
				"note": "Applied together with this check's own decision. Read the stored state afterwards with list_schedules."}), nil
		}
		// In a chat turn the model's own reply is the answer; in a wake-up
		// nobody else is talking, so the traveler is told here.
		item, err := e.s.applyCheckChangeFromRun(ctx, e.ident.ID, run.conversation, change, run.currentID != "", run)
		switch {
		case errors.Is(err, dailybrief.ErrStale):
			run.note("manage_check", "error", "changed")
			return changedCheckResult(), nil
		case errors.Is(err, errCheckNotFound):
			run.note("manage_check", "error", "not_found")
			return toolErr("not_found"), nil
		case errors.Is(err, errCheckFixed):
			run.note("manage_check", "error", "fixed_reminder")
			return toolErr("fixed_reminder"), nil
		case errors.Is(err, errCheckStale):
			run.note("manage_check", "error", "stale")
			return staleCheckResult(), nil
		case errors.Is(err, errInvalidArgs), errors.Is(err, dailybrief.ErrInvalid):
			run.note("manage_check", "error", "invalid")
			return toolErr("invalid"), nil
		case err != nil:
			run.note("manage_check", "error", "unavailable")
			return toolErr("store_unavailable"), nil
		}
		run.note("manage_check", "ok", change.Action)
		return toolOK(checkSummary(item), "companion_check"), nil
	},
}

// staleCheckResult tells the model to read the task again instead of
// guessing: the traveler changed it after the model last saw it.
func staleCheckResult() ToolResult {
	return ToolResult{Status: "error", Error: "stale",
		Data: gin.H{"note": "This check changed after you read it. Call list_schedules again and retry with the current revision."}}
}

// changedCheckResult ends the attempts on a task that changed under the
// wake-up: its decision is fenced on the version it was claimed for, so
// nothing from this wake-up will be delivered.
func changedCheckResult() ToolResult {
	return ToolResult{Status: "error", Error: "changed",
		Data: gin.H{"note": "This check changed while you were deciding, so nothing from this wake-up will be delivered. Do not retry: finish quietly."}}
}

// invalidCheckChangeResult lets the model correct a malformed call instead of
// losing the wake-up to one missing field.
func invalidCheckChangeResult() ToolResult {
	return ToolResult{Status: "error", Error: "invalid_arguments",
		Data: gin.H{"note": "manage_check needs id, action and the revision of that check as you read it from list_schedules. Correct the call and try once more."}}
}

// chatManageCheckTool is the same store path from a chat turn. It only
// narrows: the traveler said the errand is done or the plan changed.
var chatManageCheckTool = &toolDef{
	name:        "manage_check",
	description: "Retire, reopen or rewrite a discretionary companion check of this conversation, only when the traveler's own message says the errand is done or the plan changed. Never use it for a fixed reminder and never on a guess. Pass the revision you read from list_schedules; if the answer is stale, read list_schedules again and retry with the current revision. Read the returned state as the stored result.",
	inputSchema: checkManageTool.inputSchema,
	run:         checkManageTool.run,
}

var checkResultsTool = &toolDef{
	name:        "read_check_results",
	description: "Read what this conversation's checks actually did recently: outcome, the short reason that decision recorded, whether a push was accepted, why an alert did not reach a device, and whether the traveler has seen it. Use it before repeating something or before claiming a message was delivered. outcome failed means that run could not reach a decision; one such row with the reason gave_up means the companion paused that task and said so in the conversation. pushReason says what happened to the alert: queued means no attempt was made yet; no_device, lease_expired, revoked, not_authorized, muted_today, superseded, stale, sender_unavailable, token_invalid, rejected and unknown all mean it did not arrive (superseded: the task changed after this decision, so the alert was withdrawn); already_seen means the traveler had already read it in the app; only accepted means APNs took it, and that is still not proof of a banner on the device.",
	inputSchema: noArgSchema,
	run: func(ctx context.Context, e *toolEnv, raw json.RawMessage) (ToolResult, error) {
		var args struct{}
		if err := decodeToolArgs(raw, &args); err != nil {
			return ToolResult{}, err
		}
		run := e.check
		if run == nil {
			return toolErr("unavailable"), nil
		}
		rows, err := e.s.companionRuns.postgres.db.QueryContext(ctx, `SELECT r.id::text,r.check_id::text,r.occurred_at,r.outcome,r.push_state,r.push_reason,r.seen,r.local_reminder,r.trace_enc
 FROM harness.companion_check_results r JOIN harness.companion_checks c ON c.owner_id=r.owner_id AND c.id=r.check_id
 WHERE r.owner_id=$1 AND c.conversation_id=$2 ORDER BY r.occurred_at DESC LIMIT 10`, e.ident.ID, run.conversation)
		if err != nil {
			return toolErr("store_unavailable"), nil
		}
		defer rows.Close()
		out := []gin.H{}
		for rows.Next() {
			var id, checkID, outcome, pushState, pushReason string
			var at time.Time
			var seen, localReminder bool
			var trace []byte
			if err = rows.Scan(&id, &checkID, &at, &outcome, &pushState, &pushReason, &seen, &localReminder, &trace); err != nil {
				return toolErr("store_unavailable"), nil
			}
			// The judgment behind a silence is part of what this check did.
			reason := ""
			if len(trace) > 0 {
				if plain, e := e.s.crypto.Open(TokenAAD(e.ident.ID, "check-trace/"+id), trace); e == nil {
					var entries []checkTraceEntry
					if json.Unmarshal(plain, &entries) == nil {
						for _, entry := range entries {
							if entry.Name == "decision" {
								reason = entry.Detail
							}
						}
					}
				}
			}
			out = append(out, gin.H{"id": id, "checkId": checkID, "at": at, "outcome": outcome,
				"reason":    reason,
				"pushState": pushState, "pushReason": pushReason, "seen": seen, "localReminder": localReminder})
		}
		if err = rows.Err(); err != nil {
			return toolErr("store_unavailable"), nil
		}
		run.note("read_check_results", "ok", "")
		return toolOK(gin.H{"results": out, "coverage": "last 10 results of this conversation"}), nil
	},
}
