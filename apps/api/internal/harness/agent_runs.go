package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/gin-gonic/gin"
)

func (s *Server) initAgentRuns() {
	postgres, ok := s.store.(*PostgresStore)
	if ok && postgres != nil && postgres.db != nil && s.agentModel != nil && s.crypto != nil {
		s.agentRuns = &agentRunStore{postgres: postgres, cipher: s.crypto}
	}
}

func (s *Server) registerAgentRuns(r *gin.Engine) {
	group := r.Group("/v1/harness/chat-runs", s.AuthMiddleware, func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
	})
	group.GET("/capabilities", func(c *gin.Context) {
		c.JSON(http.StatusOK, gin.H{"available": s.agentRuns != nil})
	})
	group.Use(func(c *gin.Context) {
		if s.agentRuns == nil {
			c.AbortWithStatusJSON(http.StatusServiceUnavailable, gin.H{"error": "chat runs unavailable"})
		}
	})
	group.GET("/:conversation", s.listAgentRuns)
	group.GET("/:conversation/:id", s.getAgentRun)
	group.PUT("/:conversation/:id", s.putAgentRun)
	group.DELETE("/:conversation/:id", s.cancelAgentRun)
	group.POST("/:conversation/:id/reconnect", s.reconnectAgentRun)
}

func agentRunRequestKey(c *gin.Context) (agentRunKey, bool) {
	owner, _ := IdentityFrom(c)
	key := agentRunKey{owner.ID, c.Param("conversation"), c.Param("id")}
	if !briefUUID.MatchString(key.conversation) || (key.id != "" && !briefUUID.MatchString(key.id)) {
		failJSON(c, http.StatusBadRequest, "invalid chat run identity")
		return agentRunKey{}, false
	}
	return key, true
}

func agentRunError(c *gin.Context, err error) {
	switch {
	case errors.Is(err, ErrNotFound):
		failJSON(c, http.StatusNotFound, "chat run not found")
	case errors.Is(err, errAgentRunConflict), errors.Is(err, ErrStaleConnection):
		failJSON(c, http.StatusConflict, "chat run changed")
	case errors.Is(err, errAgentRunAccess):
		failJSON(c, http.StatusForbidden, "chat run access unavailable")
	case errors.Is(err, errAgentRunLimit):
		failJSON(c, http.StatusTooManyRequests, "chat run limit reached")
	default:
		failJSON(c, http.StatusServiceUnavailable, "chat run store unavailable")
	}
}

func (s *Server) listAgentRuns(c *gin.Context) {
	key, ok := agentRunRequestKey(c)
	if !ok {
		return
	}
	runs, err := s.agentRuns.list(c.Request.Context(), key.owner, key.conversation, s.now().UTC())
	if err != nil {
		agentRunError(c, err)
		return
	}
	c.JSON(http.StatusOK, gin.H{"runs": runs})
}

func (s *Server) getAgentRun(c *gin.Context) {
	key, ok := agentRunRequestKey(c)
	if !ok {
		return
	}
	run, err := s.agentRuns.read(c.Request.Context(), key, s.now().UTC())
	if err != nil {
		agentRunError(c, err)
		return
	}
	c.JSON(http.StatusOK, run)
}

func (s *Server) putAgentRun(c *gin.Context) {
	key, ok := agentRunRequestKey(c)
	if !ok {
		return
	}
	var input struct {
		Message string `json:"message"`
	}
	if decodeStrict(c, &input, maxBodyJSON) != nil {
		failJSON(c, http.StatusBadRequest, "invalid chat run request")
		return
	}
	input.Message = strings.TrimSpace(input.Message)
	if input.Message == "" || len([]rune(input.Message)) > maxMessageRunes {
		failJSON(c, http.StatusBadRequest, "invalid message")
		return
	}
	run, err := s.agentRuns.enqueue(c.Request.Context(), key, input.Message, s.now().UTC())
	if err != nil {
		agentRunError(c, err)
		return
	}
	c.JSON(http.StatusOK, run)
}

func (s *Server) cancelAgentRun(c *gin.Context) {
	key, ok := agentRunRequestKey(c)
	if !ok {
		return
	}
	run, err := s.agentRuns.cancel(c.Request.Context(), key, s.now().UTC())
	if err != nil {
		agentRunError(c, err)
		return
	}
	c.JSON(http.StatusOK, run)
}

func (s *Server) reconnectAgentRun(c *gin.Context) {
	key, ok := agentRunRequestKey(c)
	if !ok {
		return
	}
	if s.google == nil || !s.cfg.googleConfigured() {
		failJSON(c, http.StatusServiceUnavailable, "google not configured")
		return
	}
	release, err := s.limiter.Acquire(key.owner)
	if err != nil {
		agentRunError(c, errAgentRunLimit)
		return
	}
	defer release()
	now := s.now().UTC()
	ctx := c.Request.Context()
	var expected []byte
	var scopes []byte
	var epoch int64
	err = s.agentRuns.postgres.db.QueryRowContext(ctx, `SELECT j.google_account, j.google_scopes, j.google_epoch
		FROM harness.agent_chat_runs j`+agentRunJoin+`
		WHERE owner_id=$1 AND conversation_id=$2 AND id=$3 AND j.expires_at>$4
		AND j.status='waiting' AND j.google_account IS NOT NULL AND a.allowed`,
		key.owner, key.conversation, key.id, now).Scan(&expected, &scopes, &epoch)
	if errors.Is(err, sql.ErrNoRows) {
		err = ErrNotFound
	}
	if err != nil {
		agentRunError(c, err)
		return
	}
	var granted []string
	if err := json.Unmarshal(scopes, &granted); err != nil {
		agentRunError(c, err)
		return
	}
	st := StateRecord{
		UserID: key.owner, WantCalendar: contains(granted, ScopeCalendarReadonly),
		WantCalendarWrite: contains(granted, ScopeCalendarEventsOwned), WantMail: contains(granted, ScopeGmailReadonly),
		ExpectedGoogleAccount: expected, Generation: epoch,
		ExpectedChatConversation: key.conversation, ExpectedChatRun: key.id,
	}
	url, expires, err := s.createGoogleAuthorization(ctx, st, now)
	if err != nil {
		agentRunError(c, err)
		return
	}
	c.JSON(http.StatusOK, gin.H{"authorization_url": url, "expires_at": expires.Format(time.RFC3339)})
}

// RunAgentChats starts a bounded set of database workers on the server lifetime.
// A disconnected UI has no ownership of an executing context.
func (s *Server) RunAgentChats(ctx context.Context) {
	if s.agentRuns == nil {
		return
	}
	var workers sync.WaitGroup
	const count = 2
	workers.Add(count)
	for i := 0; i < count; i++ {
		go func(maintainer bool) {
			defer workers.Done()
			timer := time.NewTimer(0)
			defer timer.Stop()
			var maintained time.Time
			for {
				select {
				case <-ctx.Done():
					return
				case <-timer.C:
				}
				now := s.now().UTC()
				if maintainer && now.Sub(maintained) >= time.Minute {
					if s.agentRuns.maintain(ctx, now) == nil {
						maintained = now
					}
				}
				run, err := s.agentRuns.claim(ctx, now)
				if err == nil && run != nil {
					s.processAgentChat(ctx, *run)
					timer.Reset(0)
				} else {
					timer.Reset(time.Second)
				}
			}
		}(i == 0)
	}
	workers.Wait()
}

func (s *Server) processAgentChat(lifetime context.Context, run claimedAgentRun) {
	ctx, cancel := context.WithTimeout(lifetime, 115*time.Second)
	defer cancel()
	prior := &chatCheckpoint{ToolCalls: []ChatTrace{}, Sources: []string{}}
	if len(run.checkpoint) > 0 {
		if json.Unmarshal(run.checkpoint, &prior) != nil || prior == nil ||
			len(prior.Receipts) > len(prior.Plan) || prior.ModelRounds > MaxChatRounds ||
			prior.ToolDispatches > MaxToolCallsPerChat {
			_ = s.agentRuns.finish(lifetime, run, s.now().UTC(), "failed", "checkpoint_unavailable", nil)
			return
		}
	}
	prior.ReferenceAt = run.createdAt.UTC()
	// Recheck the persistent claim while a model/provider round is outstanding.
	// Save and finish independently enforce the claim at the write boundary.
	watchDone := make(chan struct{})
	go func() {
		defer close(watchDone)
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				held, err := s.agentRuns.held(ctx, run, s.now().UTC())
				if err != nil || !held {
					cancel()
					return
				}
			}
		}
	}()
	defer func() { cancel(); <-watchDone }()

	result, err := s.runChatResumable(ctx, Identity{ID: run.key.owner}, run.message, prior, func(state chatCheckpoint) error {
		payload, err := json.Marshal(state)
		if err != nil {
			return err
		}
		phase := "planning"
		if state.PlanReady {
			phase = "reading"
			if len(state.Receipts) == len(state.Plan) {
				phase = "synthesizing"
			}
		}
		return s.agentRuns.save(ctx, run, s.now().UTC(), phase, state.ToolDispatches, payload)
	})
	if lifetime.Err() != nil || errors.Is(err, errAgentRunLease) || errors.Is(err, context.Canceled) {
		return
	}
	now := s.now().UTC()
	if err != nil {
		code := "model_unavailable"
		switch {
		case errors.Is(err, errChatAuthorityChanged):
			code = "authorization_changed"
		case errors.Is(err, context.DeadlineExceeded):
			code = "execution_budget"
		}
		_ = s.agentRuns.finish(lifetime, run, now, "failed", code, nil)
		return
	}

	status, failure := "completed", ""
	reply := &result.Reply
	if result.SynthesisFailed || len(result.Issues) != 0 {
		status = "failed"
		if len(result.Reply.Sources) != 0 {
			status = "partial"
		}
		if result.SynthesisFailed {
			failure = "model_unavailable"
		}
	}
	for _, issue := range result.Issues {
		if issue.Code == "reauthorization_required" && run.reconnectPossible && run.attempt < maxAgentRunAttempts {
			status, failure = "waiting", "reauthorization_required"
			if len(result.Reply.Sources) == 0 {
				reply = nil
			}
			break
		}
	}
	_ = s.agentRuns.finish(lifetime, run, now, status, failure, reply)
}
