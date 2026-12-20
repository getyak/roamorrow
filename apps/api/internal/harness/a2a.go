package harness

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"net/http"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/gin-gonic/gin"
)

const (
	personalA2AGrantPath = "/v1/harness/a2a/grant"
	personalA2AGrantTTL  = 24 * time.Hour
	personalA2ATaskCap   = 60
	personalA2ABodyCap   = 2 << 20
)

type personalA2AGrant struct {
	token     [32]byte
	expires   time.Time
	tasks     map[string]*personalA2ATask
	byMessage map[string]*personalA2ATask
}

type personalA2ATask struct {
	id, state, reply string
	input            [32]byte
	updated          time.Time
	cancel           context.CancelFunc
	done             chan struct{}
}

type personalA2AGateway struct {
	server   *Server
	lifetime context.Context
	ownerID  string
	mu       sync.Mutex
	grant    *personalA2AGrant
}

// RegisterPersonalA2A mounts the single-owner travel assistant routes on its
// own loopback router. The first-party mode checks the owning account.
func (s *Server) RegisterPersonalA2A(r *gin.Engine, lifetime context.Context, origin, ownerID string) {
	g := &personalA2AGateway{server: s, lifetime: lifetime, ownerID: ownerID}
	r.Use(func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
		c.Header("X-Content-Type-Options", "nosniff")
		if c.GetHeader("Origin") != "" {
			c.AbortWithStatus(http.StatusForbidden)
			return
		}
		if strings.HasPrefix(c.Request.URL.Path, "/a2a/") {
			version := c.GetHeader("A2A-Version")
			if version == "" {
				version = c.Query("A2A-Version")
			}
			if version != "1.0" {
				failJSON(c, http.StatusBadRequest, "A2A-Version must be 1.0")
				c.Abort()
				return
			}
		}
		c.Next()
	})
	r.GET("/.well-known/agent-card.json", func(c *gin.Context) {
		c.JSON(http.StatusOK, gin.H{
			"name": "Roamorrow", "description": "Personal travel companion for walking plans and trip questions.",
			"version": "1.0.0", "capabilities": gin.H{"streaming": false},
			"supportedInterfaces":  []gin.H{{"url": origin + "/a2a", "protocolBinding": "HTTP+JSON", "protocolVersion": "1.0"}},
			"securitySchemes":      gin.H{"personalGrant": gin.H{"httpAuthSecurityScheme": gin.H{"scheme": "Bearer"}}},
			"securityRequirements": []gin.H{{"schemes": gin.H{"personalGrant": gin.H{"scopes": []string{}}}}},
			"defaultInputModes":    []string{"text/plain"}, "defaultOutputModes": []string{"text/plain"},
			"skills": []gin.H{{
				"id": "travel-chat", "name": "Travel advice", "description": "Answer travel questions and suggest walking itineraries.",
				"tags": []string{"travel", "walking"}, "examples": []string{"Plan a relaxed one-hour walk in Hangzhou."},
			}},
		})
	})

	owner := r.Group("", s.AuthMiddleware, func(c *gin.Context) {
		id, ok := IdentityFrom(c)
		if !ok || ownerID == "" || id.ID != ownerID {
			c.AbortWithStatusJSON(http.StatusForbidden, gin.H{"error": "only the configured Roamorrow owner can manage the grant"})
			return
		}
		c.Next()
	})
	owner.POST(personalA2AGrantPath, g.createGrant)
	owner.DELETE(personalA2AGrantPath, g.revokeGrant)
	r.POST("/a2a/:operation", func(c *gin.Context) {
		if c.Param("operation") != "message:send" {
			c.Status(http.StatusNotFound)
			return
		}
		g.sendMessage(c)
	})
	r.GET("/a2a/tasks/:id", g.taskStatus)
	r.POST("/a2a/tasks/:operation", g.cancelTask)
}

func (g *personalA2AGateway) clearGrant() {
	if g.grant != nil {
		for _, task := range g.grant.tasks {
			if task.state == "TASK_STATE_WORKING" {
				g.complete(task, "TASK_STATE_CANCELED", "")
			}
		}
		g.grant = nil
	}
}

func (g *personalA2AGateway) activeGrant() *personalA2AGrant {
	if g.grant != nil && !g.server.now().Before(g.grant.expires) {
		g.clearGrant()
	}
	return g.grant
}

func (g *personalA2AGateway) authorize(c *gin.Context) *personalA2AGrant {
	grant := g.activeGrant()
	token, ok := strings.CutPrefix(c.GetHeader("Authorization"), "Bearer ")
	if grant != nil && ok && len(token) == 47 && strings.HasPrefix(token, "rma_") {
		hash := sha256.Sum256([]byte(token))
		if subtle.ConstantTimeCompare(hash[:], grant.token[:]) == 1 {
			if g.server.cfg.FirstPartyAuth {
				var active bool
				if g.server.accountAuth == nil {
					return nil
				}
				err := g.server.accountAuth.db.QueryRowContext(c.Request.Context(), `SELECT EXISTS
                    (SELECT 1 FROM harness.accounts WHERE id::text=$1 AND disabled_at IS NULL)`, g.ownerID).Scan(&active)
				if err != nil {
					failJSON(c, http.StatusServiceUnavailable, "account service unavailable")
					return nil
				}
				if active {
					return grant
				}
				g.clearGrant()
			} else {
				return grant
			}
		}
	}
	c.Header("WWW-Authenticate", "Bearer")
	failJSON(c, http.StatusUnauthorized, "valid Roamorrow Agent grant required")
	return nil
}

func (g *personalA2AGateway) createGrant(c *gin.Context) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.server.agentModel == nil {
		failJSON(c, http.StatusServiceUnavailable, "travel model not configured")
		return
	}
	if g.activeGrant() != nil {
		failJSON(c, http.StatusConflict, "revoke the existing Agent grant before replacing it")
		return
	}
	random, err := randomToken(32)
	if err != nil {
		failJSON(c, http.StatusInternalServerError, "could not create Agent grant")
		return
	}
	token := "rma_" + random
	g.grant = &personalA2AGrant{
		token: sha256.Sum256([]byte(token)), expires: g.server.now().Add(personalA2AGrantTTL),
		tasks: make(map[string]*personalA2ATask), byMessage: make(map[string]*personalA2ATask),
	}
	c.JSON(http.StatusCreated, gin.H{"token": token, "expiresAt": g.grant.expires, "scope": "travel-chat"})
}

func (g *personalA2AGateway) revokeGrant(c *gin.Context) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.clearGrant()
	c.Status(http.StatusNoContent)
}

type personalA2AMessage struct {
	Role      string          `json:"role"`
	MessageID string          `json:"messageId"`
	TaskID    string          `json:"taskId"`
	ContextID string          `json:"contextId"`
	Metadata  json.RawMessage `json:"metadata,omitempty"`
	Parts     []struct {
		Text      string          `json:"text"`
		Kind      string          `json:"kind,omitempty"`
		Data      json.RawMessage `json:"data,omitempty"`
		File      json.RawMessage `json:"file,omitempty"`
		Metadata  json.RawMessage `json:"metadata,omitempty"`
		MediaType string          `json:"mediaType,omitempty"`
	} `json:"parts"`
}

func personalA2AText(message personalA2AMessage) string {
	if message.Role != "ROLE_USER" || strings.TrimSpace(message.MessageID) == "" || len(message.MessageID) > 160 ||
		strings.IndexFunc(message.MessageID, unicode.IsControl) >= 0 ||
		message.TaskID != "" || message.ContextID != "" || len(message.Parts) != 1 {
		return ""
	}
	part := message.Parts[0]
	if len(part.Data) != 0 || len(part.File) != 0 || (part.Kind != "" && part.Kind != "text") ||
		(part.MediaType != "" && part.MediaType != "text/plain") {
		return ""
	}
	text := strings.TrimSpace(part.Text)
	// AgentRoom includes authorized context for agents that use it. This
	// connection passes only the current question to the travel model.
	if strings.HasPrefix(text, "{") {
		var envelope struct {
			Request string `json:"request"`
		}
		if json.Unmarshal([]byte(text), &envelope) != nil {
			return ""
		}
		text = strings.TrimSpace(envelope.Request)
	}
	if utf8.RuneCountInString(text) > maxMessageRunes {
		return ""
	}
	return text
}

type a2aSendRequest struct {
	Message       personalA2AMessage `json:"message"`
	Configuration struct {
		ReturnImmediately   bool            `json:"returnImmediately"`
		AcceptedOutputModes []string        `json:"acceptedOutputModes,omitempty"`
		HistoryLength       uint32          `json:"historyLength,omitempty"`
		PushNotification    json.RawMessage `json:"taskPushNotificationConfig,omitempty"`
	} `json:"configuration,omitempty"`
	Metadata json.RawMessage `json:"metadata,omitempty"`
}

func (g *personalA2AGateway) sendMessage(c *gin.Context) {
	var body a2aSendRequest
	parseErr := decodeStrict(c, &body, personalA2ABodyCap)
	g.mu.Lock()
	grant := g.authorize(c)
	if grant == nil {
		g.mu.Unlock()
		return
	}
	if parseErr != nil || len(body.Configuration.PushNotification) != 0 {
		g.mu.Unlock()
		failJSON(c, http.StatusBadRequest, "invalid Agent message or unsupported notification configuration")
		return
	}
	text := personalA2AText(body.Message)
	if text == "" {
		g.mu.Unlock()
		failJSON(c, http.StatusBadRequest, "send a single travel question of up to 4000 characters")
		return
	}
	task := g.admit(c, grant, body.Message.MessageID, text)
	g.mu.Unlock()
	if task == nil {
		return
	}
	if !body.Configuration.ReturnImmediately {
		select {
		case <-task.done:
		case <-c.Request.Context().Done():
			return // The admitted task remains queryable and is never re-run.
		}
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.activeGrant() != grant {
		c.Header("WWW-Authenticate", "Bearer")
		failJSON(c, http.StatusUnauthorized, "valid Roamorrow Agent grant required")
		return
	}
	c.JSON(http.StatusOK, gin.H{"task": g.taskView(task)})
}

func (g *personalA2AGateway) admit(c *gin.Context, grant *personalA2AGrant, messageID, text string) *personalA2ATask {
	hash := sha256.Sum256([]byte(text))
	if old := grant.byMessage[messageID]; old != nil {
		if hash != old.input {
			failJSON(c, http.StatusConflict, "message ID already used")
			return nil
		}
		return old
	}
	if len(grant.tasks) >= personalA2ATaskCap {
		failJSON(c, http.StatusTooManyRequests, "Agent grant task limit reached")
		return nil
	}
	id, err := randomToken(24)
	if err != nil {
		failJSON(c, http.StatusInternalServerError, "could not create Agent task")
		return nil
	}
	release, err := g.server.limiter.Acquire("personal-a2a")
	if err != nil {
		c.Header("Retry-After", "60")
		failJSON(c, http.StatusTooManyRequests, "Agent task rate limited")
		return nil
	}
	deadline := g.server.now().Add(120 * time.Second)
	if grant.expires.Before(deadline) {
		deadline = grant.expires
	}
	ctx, cancel := context.WithDeadline(g.lifetime, deadline)
	task := &personalA2ATask{
		id: id, input: hash, state: "TASK_STATE_WORKING", updated: g.server.now().UTC(), cancel: cancel, done: make(chan struct{}),
	}
	grant.byMessage[messageID] = task
	grant.tasks[id] = task
	go g.run(ctx, grant, task, text, release)
	return task
}

func (g *personalA2AGateway) run(ctx context.Context, grant *personalA2AGrant, task *personalA2ATask, text string, release func()) {
	defer release()
	defer task.cancel()
	reply, err := g.server.agentModel.Chat(ctx, ChatRequest{Messages: []ChatMsg{
		{Role: "system", Content: chatSystemPrompt + " This connection has no data tools. Use only the current request for personal details. Label uncertain opening hours, route times and conditions."},
		{Role: "user", Content: text},
	}})
	g.mu.Lock()
	defer g.mu.Unlock()
	if task.state != "TASK_STATE_WORKING" || g.activeGrant() != grant {
		return
	}
	text = strings.TrimSpace(reply.Content)
	if err != nil || ctx.Err() != nil || len(reply.ToolCalls) != 0 || text == "" {
		g.complete(task, "TASK_STATE_FAILED", "")
		return
	}
	g.complete(task, "TASK_STATE_COMPLETED", text)
}

func (g *personalA2AGateway) complete(task *personalA2ATask, state, text string) {
	task.state, task.reply, task.updated = state, text, g.server.now().UTC()
	task.cancel()
	close(task.done)
}

func (g *personalA2AGateway) taskView(task *personalA2ATask) gin.H {
	status := gin.H{"state": task.state, "timestamp": task.updated}
	var progress string
	switch task.state {
	case "TASK_STATE_WORKING":
		progress = "Roamorrow 正在整理旅行建议。"
	case "TASK_STATE_FAILED":
		progress = "Roamorrow 未收到模型的有效回复。"
	}
	if progress != "" {
		status["message"] = gin.H{
			"role": "ROLE_AGENT", "messageId": task.id + task.state, "contextId": task.id,
			"taskId": task.id, "parts": []gin.H{{"text": progress}},
		}
	}
	view := gin.H{"id": task.id, "contextId": task.id, "status": status}
	if task.reply != "" {
		view["artifacts"] = []gin.H{{"artifactId": task.id, "parts": []gin.H{{"text": task.reply}}}}
	}
	return view
}

func (g *personalA2AGateway) taskStatus(c *gin.Context) {
	g.mu.Lock()
	defer g.mu.Unlock()
	grant := g.authorize(c)
	if grant == nil {
		return
	}
	task := grant.tasks[c.Param("id")]
	if task == nil {
		failJSON(c, http.StatusNotFound, "Agent task not found")
		return
	}
	c.JSON(http.StatusOK, g.taskView(task))
}

func (g *personalA2AGateway) cancelTask(c *gin.Context) {
	g.mu.Lock()
	defer g.mu.Unlock()
	grant := g.authorize(c)
	if grant == nil {
		return
	}
	id, ok := strings.CutSuffix(c.Param("operation"), ":cancel")
	task := grant.tasks[id]
	if !ok || task == nil {
		failJSON(c, http.StatusNotFound, "Agent task not found")
		return
	}
	switch task.state {
	case "TASK_STATE_WORKING":
		g.complete(task, "TASK_STATE_CANCELED", "")
	case "TASK_STATE_CANCELED":
	default:
		failJSON(c, http.StatusConflict, "Agent task is already terminal")
		return
	}
	c.JSON(http.StatusOK, g.taskView(task))
}
