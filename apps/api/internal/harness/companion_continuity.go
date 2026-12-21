package harness

import (
	"context"
	"database/sql"
	"errors"
	"net/http"

	"github.com/gin-gonic/gin"
)

type accountMessage struct {
	companionMessage
	Conversation string `json:"conversation"`
	ReplyTo      string `json:"replyTo,omitempty"`
}

type accountTimeline struct {
	Home     string           `json:"home"`
	Cursor   int64            `json:"cursor"`
	More     bool             `json:"more"`
	Messages []accountMessage `json:"messages"`
	Active   int              `json:"active"`
}

func (s *Server) syncCompanionTimeline(c *gin.Context) {
	var input struct {
		Cursor int64 `json:"cursor"`
	}
	if decodeStrict(c, &input, 1024) != nil || input.Cursor < 0 {
		c.AbortWithStatus(http.StatusBadRequest)
		return
	}
	user, _ := IdentityFrom(c)
	page, err := s.companionRuns.timeline(c.Request.Context(), user.ID, input.Cursor)
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	c.JSON(http.StatusOK, page)
}

// Serialize first login with existing owner-scoped writes. Prefer the active
// schedule context, then the most recent chat. Never move an encrypted row.
func (s *companionRunStore) home(ctx context.Context, owner string) (string, error) {
	var id string
	const lookup = `SELECT conversation_id::text FROM harness.companion_conversations WHERE owner_id=$1 AND is_home`
	err := s.postgres.db.QueryRowContext(ctx, lookup, owner).Scan(&id)
	if !errors.Is(err, sql.ErrNoRows) {
		return id, err
	}
	tx, err := beginCompanionWrite(ctx, s.postgres, owner)
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	err = tx.QueryRowContext(ctx, lookup, owner).Scan(&id)
	if errors.Is(err, sql.ErrNoRows) {
		err = tx.QueryRowContext(ctx, `INSERT INTO harness.companion_conversations(owner_id,conversation_id,created_at,updated_at,is_home)
 VALUES($1,COALESCE(
 (SELECT conversation_id FROM harness.companion_checks WHERE owner_id=$1 AND due IS NOT NULL GROUP BY conversation_id ORDER BY count(*) DESC, conversation_id LIMIT 1),
 (SELECT conversation_id FROM harness.companion_conversations WHERE owner_id=$1 ORDER BY updated_at DESC,conversation_id LIMIT 1),
 (SELECT conversation_id FROM harness.companion_checks WHERE owner_id=$1 ORDER BY conversation_id LIMIT 1),
 gen_random_uuid()),now(),now(),true)
 ON CONFLICT(owner_id,conversation_id) DO UPDATE SET is_home=true RETURNING conversation_id::text`, owner).Scan(&id)
	}
	if err != nil {
		return "", err
	}
	return id, tx.Commit()
}

func (s *companionRunStore) timeline(ctx context.Context, owner string, cursor int64) (accountTimeline, error) {
	p := accountTimeline{Cursor: cursor, Messages: []accountMessage{}}
	home, err := s.home(ctx, owner)
	if err != nil {
		return p, err
	}
	p.Home = home
	err = s.postgres.db.QueryRowContext(ctx, `SELECT count(*) FROM harness.companion_runs WHERE owner_id=$1 AND status IN ('queued','running','waiting') AND expires_at>now()`, owner).Scan(&p.Active)
	if err != nil {
		return p, err
	}
	// All production message writers hold the owner generation lock before
	// allocating a sync_id. Tied clocks and late replies therefore cannot skip a row.
	const size = 32
	rows, err := s.postgres.db.QueryContext(ctx, `SELECT sync_id,conversation_id::text,id::text,role,text_enc,created_at,COALESCE(reply_to::text,'')
 FROM harness.companion_messages WHERE owner_id=$1 AND sync_id>$2 ORDER BY sync_id LIMIT $3`, owner, cursor, size+1)
	if err != nil {
		return p, err
	}
	defer rows.Close()
	bytes := 0
	for rows.Next() {
		if len(p.Messages) == size || bytes >= 192<<10 {
			p.More = true
			break
		}
		var msg accountMessage
		var sealed []byte
		if err = rows.Scan(&p.Cursor, &msg.Conversation, &msg.ID, &msg.Role, &sealed, &msg.CreatedAt, &msg.ReplyTo); err != nil {
			return p, err
		}
		data, err := s.cipher.Open(companionMessageAAD(owner, msg.Conversation, msg.ID, "text"), sealed)
		if err != nil {
			return p, err
		}
		msg.Text = string(data)
		bytes += len(data)
		p.Messages = append(p.Messages, msg)
	}
	return p, rows.Err()
}
