package harness

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gin-gonic/gin"
)

func (s *Server) dshCompanionEnabled() bool {
	return s.cfg.CompanionRuntime == "dsh_openai" || s.cfg.CompanionRuntime == "dsh_deepseek"
}

func (s *Server) initCompanionRuns() {
	postgres, ok := s.store.(*PostgresStore)
	if ok && postgres != nil && postgres.db != nil && (s.agentModel != nil || s.dshCompanionEnabled()) && s.crypto != nil {
		if apns := newBriefAPNs(s.cfg); apns != nil {
			s.checkPush = apns.sendCheck
			s.checkActivityPush = apns.sendActivity
		}
		s.companionRuns = &companionRunStore{postgres: postgres, cipher: s.crypto}
	}
}

func (s *Server) registerCompanionRuns(r *gin.Engine) {
	s.registerChecks(r)
	group := r.Group("/v1/harness/companion-runs", s.AuthMiddleware, func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
	})
	group.GET("/capabilities", func(c *gin.Context) {
		ident, _ := IdentityFrom(c)
		c.JSON(http.StatusOK, gin.H{"available": s.companionRuns.available() && s.dshCompanionEnabled(), "catalog_version": 2, "runtime": s.cfg.CompanionRuntime, "tools": s.companionCatalog(ident.ID)})
	})
	group.Use(func(c *gin.Context) {
		if !s.companionRuns.available() {
			c.AbortWithStatusJSON(http.StatusServiceUnavailable, gin.H{"error": "companion runs unavailable"})
		}
	})
	group.POST("", s.createCompanionRun)
	group.GET("/:conversation/:id", s.getCompanionRun)
	group.DELETE("/:conversation/:id", s.cancelCompanionRun)
	group.POST("/:conversation/:id/tool-results", s.submitCompanionToolResult)

	conversations := r.Group("/v1/harness/companion-conversations", s.AuthMiddleware, func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
	})
	conversations.Use(func(c *gin.Context) {
		if !s.companionRuns.available() {
			c.AbortWithStatusJSON(http.StatusServiceUnavailable, gin.H{"error": "companion runs unavailable"})
		}
	})
	conversations.GET("/:conversation/messages", s.listCompanionMessages)
	conversations.POST("/sync", s.syncCompanionTimeline)
}

func companionRunError(c *gin.Context, err error) {
	switch {
	case errors.Is(err, ErrNotFound):
		failJSON(c, http.StatusNotFound, "companion run not found")
	case errors.Is(err, errCompanionConflict):
		failJSON(c, http.StatusConflict, "companion run changed")
	case errors.Is(err, errCompanionAccess):
		failJSON(c, http.StatusForbidden, "companion run access unavailable")
	case errors.Is(err, errCompanionLimit):
		failJSON(c, http.StatusTooManyRequests, "companion run limit reached")
	default:
		failJSON(c, http.StatusServiceUnavailable, "companion run store unavailable")
	}
}

func companionRequestKey(c *gin.Context) (companionKey, bool) {
	owner, _ := IdentityFrom(c)
	key := companionKey{owner.ID, c.Param("conversation"), c.Param("id")}
	if !briefUUID.MatchString(key.conversation) || !briefUUID.MatchString(key.id) {
		failJSON(c, http.StatusBadRequest, "invalid companion run identity")
		return companionKey{}, false
	}
	return key, true
}

type createCompanionRunRequest struct {
	ConversationID string                `json:"conversation_id"`
	RunID          string                `json:"run_id"`
	MessageID      string                `json:"message_id"`
	Text           string                `json:"text"`
	Context        *companionTurnContext `json:"context,omitempty"`
}

func (s *Server) createCompanionRun(c *gin.Context) {
	// v1 may supply fewer capabilities, but it must not select a different runtime.
	// Keep status and receipt endpoints available to finish prior checkpoints.
	if !s.dshCompanionEnabled() {
		failJSON(c, http.StatusServiceUnavailable, "Companion requires DSH")
		return
	}
	ident, _ := IdentityFrom(c)
	var input createCompanionRunRequest
	if decodeStrict(c, &input, 256<<10) != nil {
		failJSON(c, http.StatusBadRequest, "invalid companion run request")
		return
	}
	if !briefUUID.MatchString(input.ConversationID) || !briefUUID.MatchString(input.RunID) || !briefUUID.MatchString(input.MessageID) {
		failJSON(c, http.StatusBadRequest, "invalid companion run identity")
		return
	}
	text := strings.TrimSpace(input.Text)
	if text == "" || len([]rune(text)) > maxMessageRunes {
		failJSON(c, http.StatusBadRequest, "invalid message")
		return
	}
	turn := companionTurnContext{}
	if input.Context != nil {
		turn = *input.Context
	}
	if len(turn.Attachments) > 8 || len(turn.DeviceTools) > len(companionDeviceTools) || len(turn.History) >= companionHistoryLimit || len(turn.FollowUps) > 50 {
		failJSON(c, http.StatusBadRequest, "invalid companion context")
		return
	}
	for _, item := range turn.FollowUps {
		if !briefUUID.MatchString(item.ID) || len([]rune(item.Title)) > 160 {
			failJSON(c, http.StatusBadRequest, "invalid companion follow-ups")
			return
		}
	}
	for _, message := range turn.History {
		if (message.Role != "user" && message.Role != "assistant") || len([]rune(message.Text)) > 600 {
			failJSON(c, http.StatusBadRequest, "invalid companion history")
			return
		}
	}
	for _, name := range turn.DeviceTools {
		if _, ok := companionDeviceTools[name]; !ok || name == "check_visit_history" || slices.Contains(tripTools, name) {
			failJSON(c, http.StatusBadRequest, "invalid companion context")
			return
		}
	}
	turn.MultiStop = c.GetHeader("X-Roamorrow-Multistop") == "1"
	turn.PrivateEvidence = false
	turn.PrivateRecords = false
	turn.CatalogVersion = 0
	turn.SelectedTrip = false
	turn.OriginExpiresAt = nil
	// Opt-in via a header so older servers can still decode the strict v1 body.
	if inventory := c.GetHeader("X-Roamorrow-Device-Tools"); inventory != "" {
		turn.SelectedTrip = c.GetHeader("X-Roamorrow-Selected-Trip") == "1"
		if !turn.negotiateDeviceTools(inventory) {
			failJSON(c, http.StatusBadRequest, "invalid companion device catalog")
			return
		}
		if c.GetHeader("X-Roamorrow-Checks") == "1" && slices.Contains(turn.DeviceTools, briefView) && !slices.Contains(turn.DeviceTools, checkView) {
			turn.DeviceTools = append(turn.DeviceTools, checkView)
		}
		// Older v2 servers reject unknown inventory names. Negotiate this
		// extension independently so the same client can still talk to them.
		if c.GetHeader("X-Roamorrow-Device-Dining") == "1" && slices.Contains(turn.DeviceTools, locationTool) && !slices.Contains(turn.DeviceTools, diningTool) {
			turn.DeviceTools = append(turn.DeviceTools, diningTool)
		}
	} else if c.GetHeader("X-Roamorrow-Presentations") == "1" {
		turn.enablePresentations()
		if c.GetHeader("X-Roamorrow-Trips") == "1" && slices.Contains(turn.DeviceTools, "plan_route") {
			turn.DeviceTools = append(turn.DeviceTools, tripDraft, tripRead, tripEdit)
			if c.GetHeader("X-Roamorrow-Recall") == "1" {
				turn.DeviceTools = append(turn.DeviceTools, tripPace)
			}
		}
		if c.GetHeader("X-Roamorrow-Visits") == "1" && c.GetHeader("X-Roamorrow-Recall") == "1" && slices.Contains(turn.DeviceTools, "plan_route") {
			turn.DeviceTools = append(turn.DeviceTools, "check_visit_history")
		}
		if c.GetHeader("X-Roamorrow-Recall") == "1" && !slices.Contains(turn.DeviceTools, "recall_memory") {
			turn.DeviceTools = append(turn.DeviceTools, "recall_memory")
		}
	}
	// One attachment is truncated instead of rejected: the turn stays usable
	// and the prompt never grows past the per item limit.
	turn.Attachments = boundCompanionAttachments(turn.Attachments)
	now := s.now().UTC()
	key := companionKey{ident.ID, input.ConversationID, input.RunID}
	ctx := c.Request.Context()
	// The message and the run are stored in one transaction. A rejected run
	// never leaves an unanswered user message behind.
	run, err := s.companionRuns.create(ctx, key, input.MessageID, text, turn, now)
	if err != nil {
		companionRunError(c, err)
		return
	}
	c.JSON(http.StatusOK, run)
}

func (s *Server) getCompanionRun(c *gin.Context) {
	key, ok := companionRequestKey(c)
	if !ok {
		return
	}
	run, err := s.companionRuns.read(c.Request.Context(), key, s.now().UTC())
	if err != nil {
		companionRunError(c, err)
		return
	}
	c.JSON(http.StatusOK, run)
}

func (s *Server) cancelCompanionRun(c *gin.Context) {
	key, ok := companionRequestKey(c)
	if !ok {
		return
	}
	run, err := s.companionRuns.cancel(c.Request.Context(), key, s.now().UTC())
	if err != nil {
		companionRunError(c, err)
		return
	}
	c.JSON(http.StatusOK, run)
}

type companionToolResultRequest struct {
	CallID string          `json:"call_id"`
	Name   string          `json:"name"`
	Result json.RawMessage `json:"result"`
}

func (s *Server) submitCompanionToolResult(c *gin.Context) {
	key, ok := companionRequestKey(c)
	if !ok {
		return
	}
	var input companionToolResultRequest
	if decodeStrict(c, &input, maxBodyJSON) != nil {
		failJSON(c, http.StatusBadRequest, "invalid tool result")
		return
	}
	if input.CallID == "" || len(input.CallID) > 128 || len(input.Result) == 0 || len(input.Result) > companionToolContentLimit {
		failJSON(c, http.StatusBadRequest, "invalid tool result")
		return
	}
	run, err := s.companionRuns.submitDeviceResult(c.Request.Context(), key, input.CallID, input.Name, input.Result, s.now().UTC())
	if err != nil {
		companionRunError(c, err)
		return
	}
	c.JSON(http.StatusOK, run)
}

func (s *Server) listCompanionMessages(c *gin.Context) {
	ident, _ := IdentityFrom(c)
	conversation := c.Param("conversation")
	if !briefUUID.MatchString(conversation) {
		failJSON(c, http.StatusBadRequest, "invalid conversation identity")
		return
	}
	limit := companionHistoryLimit
	if raw := strings.TrimSpace(c.Query("limit")); raw != "" {
		value, err := strconv.Atoi(raw)
		if err != nil || value < 1 || value > companionHistoryMaxLimit {
			failJSON(c, http.StatusBadRequest, "invalid limit")
			return
		}
		limit = value
	}
	var before *companionCursor
	if raw := strings.TrimSpace(c.Query("before")); raw != "" {
		cursor, ok := decodeCompanionCursor(raw)
		if !ok {
			failJSON(c, http.StatusBadRequest, "invalid before cursor")
			return
		}
		before = &cursor
	}
	messages, next, err := s.companionRuns.historyPage(c.Request.Context(), ident.ID, conversation, limit, before)
	if err != nil {
		companionRunError(c, err)
		return
	}
	body := gin.H{"messages": messages}
	// The cursor points at the oldest message of this page. A device walks
	// back through the conversation with it until the page comes back empty.
	if next != nil {
		body["before"] = encodeCompanionCursor(next.CreatedAt, next.ID)
	}
	c.JSON(http.StatusOK, body)
}

// RunCompanionChats starts a bounded set of database workers on the server
// lifetime. A disconnected UI has no ownership of an executing context.
func (s *Server) RunCompanionChats(ctx context.Context) {
	if !s.companionRuns.available() {
		return
	}
	var workers sync.WaitGroup
	const count = 2
	workers.Add(count)
	for i := 0; i < count; i++ {
		go func() {
			defer workers.Done()
			timer := time.NewTimer(0)
			defer timer.Stop()
			var nextPrune time.Time
			for {
				select {
				case <-ctx.Done():
					return
				case <-timer.C:
				}
				now := s.now().UTC()
				if i == 0 && !now.Before(nextPrune) {
					if err := s.companionRuns.pruneExpired(ctx, now); err != nil {
						log.Printf("expired companion runs could not be pruned: %v", err)
					}
					nextPrune = now.Add(time.Minute)
				}
				// Runs nobody answers anymore are failed before the queue is
				// read, so a stuck run can never hold an active slot.
				if err := s.companionRuns.reapAbandoned(ctx, now); err != nil {
					log.Printf("companion runs could not be reaped: %v", err)
				}
				run, err := s.companionRuns.claim(ctx, now)
				if err == nil && run != nil {
					s.processCompanionRun(ctx, *run)
					timer.Reset(0)
				} else {
					timer.Reset(time.Second)
				}
			}
		}()
	}
	workers.Wait()
}

// companionLeaseTick is how often the lease of a running run is checked.
var companionLeaseTick = time.Second

// monitorCompanionLease keeps the lease of a claimed run alive. The lease is
// renewed as soon as less than half of it is left, so a long run is never
// taken over while it is still working. A lost lease or a failed renewal
// cancels the run: it must never keep working on a claim another worker owns.
func (s *Server) monitorCompanionLease(ctx context.Context, run claimedCompanionRun, cancel context.CancelFunc) {
	ticker := time.NewTicker(companionLeaseTick)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
		now := s.now().UTC()
		deadline, err := s.companionRuns.leaseDeadline(ctx, run, now)
		if err != nil {
			cancel()
			return
		}
		if deadline.IsZero() {
			cancel()
			return
		}
		if now.Add(companionRunLease / 2).Before(deadline) {
			// More than half of the lease is left: nothing to do.
			continue
		}
		renewed, err := s.companionRuns.renew(ctx, run, now)
		if err != nil || !renewed {
			cancel()
			return
		}
	}
}

func (s *Server) processCompanionRun(lifetime context.Context, run claimedCompanionRun) {
	// The renewable lease, explicit cancellation and worker shutdown own the lifetime.
	ctx, cancel := context.WithCancel(lifetime)
	defer cancel()
	watchDone := make(chan struct{})
	go func() {
		defer close(watchDone)
		s.monitorCompanionLease(ctx, run, cancel)
	}()
	defer func() { cancel(); <-watchDone }()

	state := run.checkpoint
	if state == nil {
		state = &companionCheckpoint{}
	}
	// The user message is read by its identity: 20 newer messages may
	// have arrived while the run waited in the queue, and the run must not
	// fail because of it.
	message, err := s.companionRuns.message(ctx, run.key.owner, run.key.conversation, run.messageID)
	if err != nil {
		s.finishCompanionRun(lifetime, run, "failed", "message_unavailable", nil)
		return
	}
	userText := message.Text
	if userText == "" {
		s.finishCompanionRun(lifetime, run, "failed", "message_unavailable", nil)
		return
	}
	// The device applies its memory epoch, delivery and redaction rules
	// before freezing context. The archive is never a source of model input.
	history := make([]companionMessage, 0, len(state.Context.History))
	for _, message := range state.Context.History {
		history = append(history, companionMessage{Role: message.Role, Text: message.Text})
	}

	save := func(next companionCheckpoint) error {
		phase := "planning"
		if len(next.Trace) != 0 {
			phase = "tools"
		}
		return s.companionRuns.save(ctx, run, s.now().UTC(), phase, next)
	}
	park := func(next companionCheckpoint) error {
		return s.companionRuns.wait(ctx, run, s.now().UTC(), next)
	}

	state.Conversation = run.key.conversation
	result, err := s.runCompanionTurn(ctx, Identity{ID: run.key.owner}, state, history, userText, save, park)
	if errors.Is(err, errCompanionWaiting) {
		return
	}
	if lifetime.Err() != nil || errors.Is(err, errCompanionLease) || errors.Is(err, context.Canceled) {
		return
	}
	if err != nil {
		code := "model_unavailable"
		if errors.Is(err, context.DeadlineExceeded) {
			code = "execution_budget"
		}
		s.finishCompanionRun(lifetime, run, "failed", code, nil)
		return
	}

	s.finishCompanionRun(lifetime, run, "completed", "", &result)
}

// finishCompanionRun persists the terminal state of a run. A failing finish is
// never swallowed: the run keeps its lease, the reaper fails it as abandoned
// and it can never block the owner's next conversation.
func (s *Server) finishCompanionRun(ctx context.Context, run claimedCompanionRun, status, failure string, reply *companionResult) {
	if err := s.companionRuns.finish(ctx, run, s.now().UTC(), status, failure, reply); err != nil {
		log.Printf("companion run %s could not be finished: %v", run.key.id, err)
	}
}
