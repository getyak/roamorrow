package harness

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"regexp"
	"time"

	"github.com/gin-gonic/gin"
)

var clientToolName = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_-]{0,63}$`)

// The device's Harness executes its own tools. The relay can only complete a
// model request. It has no location, storage, OAuth or tool-dispatch authority.
type clientModelRequest struct {
	Model             string            `json:"model,omitempty"` // Always replaced by the server model.
	Messages          []json.RawMessage `json:"messages"`
	Tools             []json.RawMessage `json:"tools,omitempty"`
	ToolChoice        string            `json:"tool_choice,omitempty"`
	ParallelToolCalls *bool             `json:"parallel_tool_calls,omitempty"`
	Stream            bool              `json:"stream"`
	MaxTokens         int               `json:"max_tokens"`
	Temperature       float64           `json:"temperature"`
	ResponseFormat    *struct {
		Type string `json:"type"`
	} `json:"response_format,omitempty"`
}

func (r clientModelRequest) valid() bool {
	if len(r.Messages) == 0 || len(r.Messages) > 96 || len(r.Tools) > 32 || r.MaxTokens < 1 || r.MaxTokens > 4096 ||
		r.Temperature < 0 || r.Temperature > 1 || (r.ToolChoice != "" && r.ToolChoice != "auto" && r.ToolChoice != "none") {
		return false
	}
	if r.ResponseFormat != nil && r.ResponseFormat.Type != "json_object" {
		return false
	}
	for _, raw := range r.Messages {
		var message struct {
			Role string `json:"role"`
		}
		if json.Unmarshal(raw, &message) != nil {
			return false
		}
		switch message.Role {
		case "system", "user", "assistant", "tool":
		default:
			return false
		}
	}
	for _, raw := range r.Tools {
		var tool struct {
			Type     string `json:"type"`
			Function struct {
				Name       string         `json:"name"`
				Parameters map[string]any `json:"parameters"`
			} `json:"function"`
		}
		if json.Unmarshal(raw, &tool) != nil || tool.Type != "function" ||
			!clientToolName.MatchString(tool.Function.Name) || tool.Function.Parameters["type"] != "object" {
			return false
		}
	}
	return true
}

func (s *Server) handleClientModel(c *gin.Context) {
	provider, ok := s.agentModel.(*deepseekClient)
	if s.modelRelay == nil && (!ok || provider == nil) {
		failJSON(c, http.StatusServiceUnavailable, "model service unavailable")
		return
	}
	var input clientModelRequest
	if decodeStrict(c, &input, 192<<10) != nil || !input.valid() {
		failJSON(c, http.StatusBadRequest, "invalid model request")
		return
	}
	identity, _ := IdentityFrom(c)
	release, err := s.limiter.Acquire(identity.ID)
	if err != nil {
		if errors.Is(err, ErrRateLimited) {
			c.Header("Retry-After", "60")
		}
		failJSON(c, http.StatusTooManyRequests, "model request limited")
		return
	}
	defer release()

	ctx, cancel := context.WithTimeout(c.Request.Context(), 80*time.Second)
	defer cancel()
	if s.modelRelay != nil {
		response, err := s.modelRelay.complete(ctx, input)
		if err != nil {
			failJSON(c, 502, "model request failed")
			return
		}
		c.Header("Cache-Control", "no-store")
		c.Data(http.StatusOK, "application/json", response)
		return
	}

	input.Model = provider.model
	payload := struct {
		clientModelRequest
		Thinking struct {
			Type string `json:"type"`
		} `json:"thinking"`
	}{clientModelRequest: input}
	payload.Thinking.Type = "disabled"
	data, err := json.Marshal(payload)
	if err != nil {
		failJSON(c, 400, "invalid model request")
		return
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, provider.url, bytes.NewReader(data))
	if err != nil {
		failJSON(c, 502, "model request failed")
		return
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+provider.apiKey)
	accept := "application/json"
	if input.Stream {
		accept = "text/event-stream, application/json"
	}
	req.Header.Set("Accept", accept)
	response, err := provider.client.Do(req)
	if err != nil {
		failJSON(c, 502, "model request failed")
		return
	}
	defer response.Body.Close()
	mimeType, _, _ := mime.ParseMediaType(response.Header.Get("Content-Type"))
	if response.StatusCode != http.StatusOK || mimeType != "application/json" && !(input.Stream && mimeType == "text/event-stream") {
		failJSON(c, 502, "model request failed")
		return
	}
	c.Header("Cache-Control", "no-store")
	c.Header("Content-Type", mimeType)
	const maxModelResponse = 2 << 20
	if mimeType == "application/json" {
		payload, err := io.ReadAll(io.LimitReader(response.Body, maxModelResponse+1))
		if err != nil || len(payload) > maxModelResponse || !json.Valid(payload) {
			failJSON(c, 502, "model response unavailable")
			return
		}
		c.Data(http.StatusOK, mimeType, payload)
		return
	}
	c.Header("X-Accel-Buffering", "no")
	reader := io.LimitReader(response.Body, maxModelResponse)
	buffer := make([]byte, 4096)
	for {
		length, err := reader.Read(buffer)
		if length > 0 {
			if _, writeErr := c.Writer.Write(buffer[:length]); writeErr != nil {
				return
			}
			c.Writer.Flush()
		}
		if err != nil {
			return
		}
	}
}
