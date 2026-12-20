package harness

import (
	"context"
	"crypto/subtle"
	"net/http"
	"time"

	"github.com/gin-gonic/gin"
)

// Deployed web, bot and scheduled city jobs use separate credentials. These
// callers can only generate text and cannot invoke account or device tools.
func (s *Server) handleServiceModel(c *gin.Context) {
	service := c.Param("service")
	token := s.cfg.ModelServiceTokens[service]
	if token == "" || subtle.ConstantTimeCompare([]byte("Bearer "+token), []byte(c.GetHeader("Authorization"))) != 1 {
		failJSON(c, http.StatusUnauthorized, "service authentication required")
		return
	}
	var input clientModelRequest
	if decodeStrict(c, &input, 192<<10) != nil || !input.valid() || input.Stream || len(input.Tools) != 0 {
		failJSON(c, http.StatusBadRequest, "invalid service model request")
		return
	}
	release, err := s.limiter.acquire("service-model/"+service, "service-model/"+service, s.limiter.perMin)
	if err != nil {
		failJSON(c, http.StatusTooManyRequests, "service model request limited")
		return
	}
	defer release()
	ctx, cancel := context.WithTimeout(c.Request.Context(), 75*time.Second)
	defer cancel()
	result, err := s.modelRelay.complete(ctx, input)
	if err != nil {
		failJSON(c, http.StatusBadGateway, "model request failed")
		return
	}
	c.Header("Cache-Control", "no-store")
	c.Data(http.StatusOK, "application/json", result)
}
