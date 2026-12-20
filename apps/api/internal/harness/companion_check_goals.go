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
type checkGoalChange struct {
	ID     string `json:"id"`
	Action string `json:"action"`
	Goal   string `json:"goal,omitempty"`
	Reason string `json:"reason,omitempty"`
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
	staged       []checkGoalChange
	trace        []checkTraceEntry
}

func (r *checkRunContext) note(name, status, detail string) {
	if r == nil {
		return
	}
	if len(detail) > 160 {
		detail = string([]rune(detail)[:160])
	}
	r.trace = append(r.trace, checkTraceEntry{Name: name, Status: status, Detail: detail})
}

func validCheckChange(c checkGoalChange) bool {
	if !dailybrief.ValidID(c.ID) {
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
// state read back from the database.
func (s *Server) applyCheckChange(ctx context.Context, owner, conversation string, change checkGoalChange) (checkState, error) {
	now := s.now()
	tx, err := beginCompanionWrite(ctx, s.companionRuns.postgres, owner)
	if err != nil {
		return checkState{}, err
	}
	defer tx.Rollback()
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
	if item.Reminder {
		return checkState{}, errCheckFixed
	}
	// One conversation's plan never reaches into another conversation's tasks.
	if conversation != "" && item.Conversation != conversation {
		return checkState{}, errCheckNotFound
	}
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
	if err = tx.Commit(); err != nil {
		return checkState{}, err
	}
	return s.readCheck(ctx, owner, id)
}

var errCheckFixed = errors.New("harness: a fixed reminder cannot be changed by the model")

// applyCheckChangeToState mutates one loaded check state in memory. It is
// shared by the immediate sibling path and by the staged path that is
// committed together with the wake-up's own decision.
func applyCheckChangeToState(item *checkState, change checkGoalChange, now time.Time) error {
	switch change.Action {
	case checkActionUpdateGoal:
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
	description: "Retire, reopen or rewrite a discretionary companion check in this conversation when the traveler's own words changed the plan. Use it when the goal is already done, no longer true, or now needs different facts. Never use it for a fixed reminder: report that instead. Read the returned state as the stored result.",
	inputSchema: map[string]any{
		"type":                 "object",
		"required":             []string{"id", "action"},
		"additionalProperties": false,
		"properties": map[string]any{
			"id":     map[string]any{"type": "string", "format": "uuid", "description": "Check id from list_schedules."},
			"action": map[string]any{"type": "string", "enum": []string{checkActionUpdateGoal, checkActionResolve, checkActionReopen}},
			"goal":   map[string]any{"type": "string", "maxLength": 1200, "description": "New self-contained goal. Required for update_goal."},
			"reason": map[string]any{"type": "string", "maxLength": 200, "description": "Short auditable reason, for example the traveler's own words."},
		},
	},
	run: func(ctx context.Context, e *toolEnv, raw json.RawMessage) (ToolResult, error) {
		var change checkGoalChange
		if err := decodeToolArgs(raw, &change); err != nil {
			return ToolResult{}, err
		}
		if !validCheckChange(change) {
			return ToolResult{}, errInvalidArgs
		}
		run := e.check
		if run == nil {
			return toolErr("unavailable"), nil
		}
		if change.ID == run.currentID {
			run.staged = append(run.staged, change)
			run.note("manage_check", "staged", change.Action)
			return toolOK(gin.H{"staged": true, "id": change.ID, "action": change.Action,
				"note": "Applied together with this check's own decision. Read the stored state afterwards with list_schedules."}), nil
		}
		item, err := e.s.applyCheckChange(ctx, e.ident.ID, run.conversation, change)
		switch {
		case errors.Is(err, errCheckNotFound):
			run.note("manage_check", "error", "not_found")
			return toolErr("not_found"), nil
		case errors.Is(err, errCheckFixed):
			run.note("manage_check", "error", "fixed_reminder")
			return toolErr("fixed_reminder"), nil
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

// chatManageCheckTool is the same store path from a chat turn. It only
// narrows: the traveler said the errand is done or the plan changed.
var chatManageCheckTool = &toolDef{
	name:        "manage_check",
	description: "Retire, reopen or rewrite a discretionary companion check of this conversation, only when the traveler's own message says the errand is done or the plan changed. Never use it for a fixed reminder and never on a guess. Read the returned state as the stored result.",
	inputSchema: checkManageTool.inputSchema,
	run:         checkManageTool.run,
}

var checkResultsTool = &toolDef{
	name:        "read_check_results",
	description: "Read what this conversation's checks actually did recently: outcome, whether a push was accepted, why an alert did not reach a device, and whether the traveler has seen it. Use it before repeating something or before claiming a message was delivered. pushReason no_device, lease_expired, revoked, not_authorized, muted_today, sender_unavailable, token_invalid, rejected and unknown all mean the alert did not arrive; only accepted means APNs took it, and that is still not proof of a banner on the device.",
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
		rows, err := e.s.companionRuns.postgres.db.QueryContext(ctx, `SELECT r.id::text,r.check_id::text,r.occurred_at,r.outcome,r.push_state,r.push_reason,r.seen,r.local_reminder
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
			if err = rows.Scan(&id, &checkID, &at, &outcome, &pushState, &pushReason, &seen, &localReminder); err != nil {
				return toolErr("store_unavailable"), nil
			}
			out = append(out, gin.H{"id": id, "checkId": checkID, "at": at, "outcome": outcome,
				"pushState": pushState, "pushReason": pushReason, "seen": seen, "localReminder": localReminder})
		}
		if err = rows.Err(); err != nil {
			return toolErr("store_unavailable"), nil
		}
		run.note("read_check_results", "ok", "")
		return toolOK(gin.H{"results": out, "coverage": "last 10 results of this conversation"}), nil
	},
}
