package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"time"
)

const (
	agentRunLease       = 130 * time.Second
	agentRunRetention   = 24 * time.Hour
	maxAgentRunAttempts = 4
)

var (
	errAgentRunConflict = errors.New("chat run identity is already in use")
	errAgentRunLimit    = errors.New("chat run limit reached")
	errAgentRunLease    = errors.New("chat run claim expired or lost")
	errAgentRunAccess   = errors.New("chat run access changed")
)

type agentRunKey struct{ owner, conversation, id string }

func (key agentRunKey) aad(purpose string) []byte {
	return TokenAAD(key.owner, "chat-run/"+key.conversation+"/"+key.id+"/"+purpose)
}

type agentRun struct {
	ID             string     `json:"id"`
	ConversationID string     `json:"conversation_id"`
	Message        string     `json:"message"`
	Status         string     `json:"status"`
	Phase          string     `json:"phase"`
	ToolCalls      int        `json:"tool_calls"`
	Failure        string     `json:"error,omitempty"`
	Result         *ChatReply `json:"result,omitempty"`
}

type claimedAgentRun struct {
	key               agentRunKey
	message           string
	createdAt         time.Time
	checkpoint        []byte
	attempt           int
	reconnectPossible bool
}

type agentRunStore struct {
	postgres *PostgresStore
	cipher   *Cipher
}

const agentRunJoin = ` JOIN harness.agent_chat_run_access a USING (owner_id, conversation_id, id) `
const agentRunColumns = `j.conversation_id, j.id, j.status, j.phase, j.failure,
	j.tool_calls, j.message_enc,
	CASE WHEN a.allowed THEN j.result_enc END,
	a.allowed OR a.reconnected`

func (s *agentRunStore) read(ctx context.Context, key agentRunKey, now time.Time) (agentRun, error) {
	row := s.postgres.db.QueryRowContext(ctx, `SELECT `+agentRunColumns+`
		FROM harness.agent_chat_runs j`+agentRunJoin+`
		WHERE owner_id=$1 AND conversation_id=$2 AND id=$3 AND j.expires_at>$4`,
		key.owner, key.conversation, key.id, now)
	return s.scan(key.owner, row)
}

type runScanner interface{ Scan(...any) error }

func (s *agentRunStore) scan(owner string, row runScanner) (agentRun, error) {
	var run agentRun
	var message, result []byte
	var allowed bool
	err := row.Scan(&run.ConversationID, &run.ID, &run.Status, &run.Phase, &run.Failure, &run.ToolCalls, &message, &result, &allowed)
	if errors.Is(err, sql.ErrNoRows) {
		return agentRun{}, ErrNotFound
	}
	if err != nil {
		return agentRun{}, err
	}
	key := agentRunKey{owner, run.ConversationID, run.ID}
	plain, err := s.cipher.Open(key.aad("message"), message)
	if err != nil {
		return agentRun{}, err
	}
	run.Message = string(plain)
	if !allowed && run.Status != "cancelled" {
		run.Status, run.Phase, run.Failure, run.ToolCalls = "failed", "finished", "authorization_changed", 0
		return run, nil
	}
	if len(result) != 0 {
		plain, err := s.cipher.Open(key.aad("result"), result)
		if err != nil {
			return agentRun{}, err
		}
		if err := json.Unmarshal(plain, &run.Result); err != nil {
			return agentRun{}, err
		}
	}
	return run, nil
}

func (s *agentRunStore) list(ctx context.Context, owner, conversation string, now time.Time) ([]agentRun, error) {
	rows, err := s.postgres.db.QueryContext(ctx, `SELECT `+agentRunColumns+`
		FROM harness.agent_chat_runs j`+agentRunJoin+`
		WHERE owner_id=$1 AND conversation_id=$2 AND j.expires_at>$3
		AND (
			(j.status IN ('queued','running','waiting') AND (a.allowed OR a.reconnected))
			OR j.id IN (SELECT recent.id FROM harness.agent_chat_runs recent
			  WHERE recent.owner_id=$1 AND recent.conversation_id=$2 AND recent.expires_at>$3
			  ORDER BY recent.updated_at DESC, recent.created_at DESC, recent.id DESC LIMIT 20)
		)
		ORDER BY j.created_at DESC, j.id DESC`, owner, conversation, now)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	runs := []agentRun{}
	for rows.Next() {
		run, err := s.scan(owner, rows)
		if err != nil {
			return nil, err
		}
		runs = append(runs, run)
	}
	return runs, rows.Err()
}

func (s *agentRunStore) enqueue(ctx context.Context, key agentRunKey, message string, now time.Time) (agentRun, error) {
	err := s.postgres.withOwnerLock(ctx, key.owner, func(tx *sql.Tx, epoch int64) error {
		var existing []byte
		err := tx.QueryRowContext(ctx, `SELECT message_enc FROM harness.agent_chat_runs
			WHERE owner_id=$1 AND conversation_id=$2 AND id=$3 AND expires_at>$4`,
			key.owner, key.conversation, key.id, now).Scan(&existing)
		if err == nil {
			plain, err := s.cipher.Open(key.aad("message"), existing)
			if err == nil && string(plain) != message {
				err = errAgentRunConflict
			}
			return err
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return err
		}

		var deleted bool
		if err := tx.QueryRowContext(ctx, `SELECT EXISTS (SELECT 1 FROM harness.account_deletion_requests WHERE user_id=$1)`,
			key.owner).Scan(&deleted); err != nil {
			return err
		}
		if deleted {
			return errAgentRunAccess
		}
		var total, active int
		if err := tx.QueryRowContext(ctx, `SELECT COUNT(*), COUNT(*) FILTER (
			WHERE j.status IN ('queued','running','waiting') AND (a.allowed OR a.reconnected))
			FROM harness.agent_chat_runs j`+agentRunJoin+`
			WHERE owner_id=$1 AND j.expires_at>$2`, key.owner, now).Scan(&total, &active); err != nil {
			return err
		}
		if total >= 60 || active >= 3 {
			return errAgentRunLimit
		}
		sealed, err := s.cipher.Seal(key.aad("message"), []byte(message))
		if err != nil {
			return err
		}

		// Retain the original request only within the advertised history window.
		if _, err := tx.ExecContext(ctx, `DELETE FROM harness.agent_chat_runs WHERE owner_id=$1 AND expires_at<=$2`, key.owner, now); err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx, `INSERT INTO harness.agent_chat_runs
			(owner_id, conversation_id, id, message_enc, created_at, updated_at, expires_at, status, phase,
			 profile_revision, google_epoch, google_account, google_scopes)
			SELECT $1, $2, $3, $4, $5, $5, $6, 'queued', 'queued',
			       CASE WHEN p.ai_context_consent THEN p.updated_at END,
			       CASE WHEN p.ai_context_consent THEN $7::bigint ELSE 0 END,
			       CASE WHEN p.ai_context_consent AND g.google_subject<>'' THEN
			            sha256(convert_to(g.google_subject, 'UTF8')) END,
			       CASE WHEN p.ai_context_consent THEN COALESCE(g.scopes - 'openid' - 'email', '[]') ELSE '[]' END
			FROM (SELECT $1::text AS user_id) owner
			LEFT JOIN harness.profiles p USING (user_id)
			LEFT JOIN harness.google_tokens g ON g.user_id=owner.user_id AND g.generation=$7`,
			key.owner, key.conversation, key.id, sealed, now, now.Add(agentRunRetention), epoch)
		return err
	})
	if err != nil {
		return agentRun{}, err
	}
	return s.read(ctx, key, now)
}

func (s *agentRunStore) cancel(ctx context.Context, key agentRunKey, now time.Time) (agentRun, error) {
	_, err := s.postgres.db.ExecContext(ctx, `UPDATE harness.agent_chat_runs
		SET status='cancelled', phase='finished', failure='', updated_at=$4, lease_until=NULL, checkpoint_enc=NULL, result_enc=NULL
		WHERE owner_id=$1 AND conversation_id=$2 AND id=$3 AND expires_at>$4
		AND status IN ('queued','running','waiting')`, key.owner, key.conversation, key.id, now)
	if err != nil {
		return agentRun{}, err
	}
	return s.read(ctx, key, now)
}

func (s *agentRunStore) claim(ctx context.Context, now time.Time) (*claimedAgentRun, error) {
	var run claimedAgentRun
	var sealed, checkpoint []byte
	err := s.postgres.db.QueryRowContext(ctx, `WITH candidate AS (
		SELECT j.owner_id, j.conversation_id, j.id, a.reconnected
		FROM harness.agent_chat_runs j`+agentRunJoin+`
		WHERE j.expires_at>$1 AND j.attempts<$2 AND (
			(a.allowed AND (j.status='queued' OR (j.status='running' AND j.lease_until<=$1))) OR a.reconnected
		)
		ORDER BY j.created_at, j.owner_id, j.conversation_id, j.id
		LIMIT 1 FOR UPDATE OF j SKIP LOCKED
	)
	UPDATE harness.agent_chat_runs j
	SET status='running', phase=CASE WHEN c.reconnected OR j.checkpoint_enc IS NULL THEN 'planning' ELSE j.phase END,
	    failure='', attempts=j.attempts+1, lease_until=$3, updated_at=$1,
	    google_epoch=j.google_epoch+CASE WHEN c.reconnected THEN 1 ELSE 0 END,
	    checkpoint_enc=CASE WHEN c.reconnected THEN NULL ELSE j.checkpoint_enc END,
	    tool_calls=CASE WHEN c.reconnected THEN 0 ELSE j.tool_calls END
	FROM candidate c WHERE (j.owner_id,j.conversation_id,j.id)=(c.owner_id,c.conversation_id,c.id)
	RETURNING j.owner_id, j.conversation_id, j.id, j.attempts, j.message_enc, j.created_at,
	          j.checkpoint_enc, j.google_account IS NOT NULL`,
		now, maxAgentRunAttempts, now.Add(agentRunLease)).Scan(&run.key.owner, &run.key.conversation,
		&run.key.id, &run.attempt, &sealed, &run.createdAt, &checkpoint, &run.reconnectPossible)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	message, err := s.cipher.Open(run.key.aad("message"), sealed)
	if err == nil && len(checkpoint) > 0 {
		run.checkpoint, err = s.cipher.Open(run.key.aad("checkpoint"), checkpoint)
	}
	if err != nil {
		return nil, s.finish(ctx, run, now, "failed", "checkpoint_unavailable", nil)
	}
	run.message = string(message)
	return &run, nil
}

// A claim is fenced by attempt number, lease, and current authority in the same
// SQL statement. The worker never infers that a completed outbound call can
// still be delivered after the task lost one of those conditions.
const agentRunClaimWhere = `
	(j.owner_id,j.conversation_id,j.id)=($1,$2,$3) AND j.attempts=$4
	AND j.lease_until>$5 AND j.expires_at>$5 AND j.status='running'
	AND (j.owner_id,j.conversation_id,j.id)=(a.owner_id,a.conversation_id,a.id) AND a.allowed`

func (s *agentRunStore) held(ctx context.Context, run claimedAgentRun, now time.Time) (bool, error) {
	var held bool
	err := s.postgres.db.QueryRowContext(ctx, `SELECT EXISTS (
		SELECT 1 FROM harness.agent_chat_runs j, harness.agent_chat_run_access a WHERE `+agentRunClaimWhere+`)`,
		run.key.owner, run.key.conversation, run.key.id, run.attempt, now).Scan(&held)
	return held, err
}

func (s *agentRunStore) save(ctx context.Context, run claimedAgentRun, now time.Time, phase string, calls int, checkpoint []byte) error {
	sealed, err := s.cipher.Seal(run.key.aad("checkpoint"), checkpoint)
	if err != nil {
		return err
	}
	result, err := s.postgres.db.ExecContext(ctx, `UPDATE harness.agent_chat_runs j
		SET phase=$6, tool_calls=$7, checkpoint_enc=$8, updated_at=$5
		FROM harness.agent_chat_run_access a WHERE `+agentRunClaimWhere,
		run.key.owner, run.key.conversation, run.key.id, run.attempt, now, phase, calls, sealed)
	return changedAgentRun(result, err)
}

func (s *agentRunStore) finish(ctx context.Context, run claimedAgentRun, now time.Time, status, failure string, reply *ChatReply) error {
	var sealed []byte
	if reply != nil {
		raw, err := json.Marshal(reply)
		if err != nil {
			return err
		}
		sealed, err = s.cipher.Seal(run.key.aad("result"), raw)
		if err != nil {
			return err
		}
	}
	phase := "finished"
	if status == "waiting" {
		phase = "waiting"
	}
	result, err := s.postgres.db.ExecContext(ctx, `UPDATE harness.agent_chat_runs j
		SET status=$6, phase=$7, failure=$8, result_enc=$9, updated_at=$5, checkpoint_enc=NULL, lease_until=NULL
		FROM harness.agent_chat_run_access a WHERE `+agentRunClaimWhere,
		run.key.owner, run.key.conversation, run.key.id, run.attempt, now, status, phase, failure, sealed)
	return changedAgentRun(result, err)
}

func changedAgentRun(result sql.Result, err error) error {
	if err != nil {
		return err
	}
	count, err := result.RowsAffected()
	if err == nil && count != 1 {
		err = errAgentRunLease
	}
	return err
}

func (s *agentRunStore) maintain(ctx context.Context, now time.Time) error {
	if _, err := s.postgres.db.ExecContext(ctx, `DELETE FROM harness.agent_chat_runs WHERE expires_at<=$1`, now); err != nil {
		return err
	}
	_, err := s.postgres.db.ExecContext(ctx, `UPDATE harness.agent_chat_runs j
		SET status='failed', phase='finished', updated_at=$1,
		    failure=CASE WHEN a.allowed THEN 'execution_budget' ELSE 'authorization_changed' END,
		    result_enc=NULL, checkpoint_enc=NULL, lease_until=NULL,
		    tool_calls=CASE WHEN a.allowed THEN j.tool_calls ELSE 0 END
		FROM harness.agent_chat_run_access a
		WHERE (j.owner_id,j.conversation_id,j.id)=(a.owner_id,a.conversation_id,a.id)
		AND j.status<>'cancelled' AND j.failure<>'authorization_changed' AND (
			(NOT a.allowed AND NOT a.reconnected) OR
			(j.attempts>=$2 AND j.status='running' AND j.lease_until<=$1)
		)`, now, maxAgentRunAttempts)
	return err
}

// lockAgentReconnect runs inside the connection's owner transaction. A late
// browser callback cannot replace a grant after a run cancellation, account
// deletion, or an account-context consent change.
func lockAgentReconnect(ctx context.Context, tx *sql.Tx, state StateRecord, now time.Time) error {
	var consent bool
	err := tx.QueryRowContext(ctx, `SELECT ai_context_consent FROM harness.profiles
		WHERE user_id=$1 FOR SHARE`, state.UserID).Scan(&consent)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && !consent) {
		return ErrStaleConnection
	}
	if err != nil {
		return err
	}
	var matched int
	err = tx.QueryRowContext(ctx, `SELECT 1 FROM harness.agent_chat_runs j`+agentRunJoin+`
		WHERE j.owner_id=$1 AND j.conversation_id=$2 AND j.id=$3 AND j.expires_at>$4
		AND j.status='waiting' AND j.google_account=$5 AND j.google_epoch=$6 AND a.allowed
		FOR UPDATE OF j`, state.UserID, state.ExpectedChatConversation, state.ExpectedChatRun, now,
		state.ExpectedGoogleAccount, state.Generation).Scan(&matched)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrStaleConnection
	}
	return err
}
