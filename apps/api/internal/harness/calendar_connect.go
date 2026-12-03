package harness

import (
	"crypto/sha256"
	"errors"
	"net/http"
	"time"

	"github.com/gin-gonic/gin"
)

func (s *Server) handleCalendarCoordinationConnect(c *gin.Context) {
	identity, _ := IdentityFrom(c)
	if s.store == nil || s.google == nil || s.crypto == nil || !s.cfg.googleConfigured() {
		failJSON(c, http.StatusServiceUnavailable, "calendar connection unavailable")
		return
	}
	var input struct {
		Write *bool `json:"write"`
	}
	if decodeStrict(c, &input, maxBodyJSON) != nil || input.Write == nil {
		failJSON(c, http.StatusBadRequest, "choose calendar read or write")
		return
	}
	release, err := s.limiter.Acquire(identity.ID)
	if err != nil {
		c.Header("Retry-After", "60")
		failJSON(c, http.StatusTooManyRequests, "rate limit exceeded")
		return
	}
	defer release()
	ctx := c.Request.Context()
	profile, err := s.store.GetProfile(ctx, identity.ID)
	if err != nil && !errors.Is(err, ErrNotFound) {
		failJSON(c, http.StatusServiceUnavailable, "store unavailable")
		return
	}
	if !profile.AIContextConsent {
		c.JSON(http.StatusForbidden, gin.H{"error": gin.H{"code": "permission_required"}})
		return
	}
	state := StateRecord{UserID: identity.ID, WantCalendar: true, WantCalendarWrite: *input.Write}
	existing, err := s.store.GetTokens(ctx, identity.ID)
	switch {
	case errors.Is(err, ErrNotFound):
		state.RequireDisconnected = true
	case err != nil:
		failJSON(c, http.StatusServiceUnavailable, "store unavailable")
		return
	case existing.GoogleSubject == "":
		c.JSON(http.StatusForbidden, gin.H{"error": gin.H{"code": "permission_required"}})
		return
	default:
		// Keep other selected scopes only for the same verified provider
		// subject and the observed connection generation.
		scope := TokenSet{Scopes: existing.Scopes}
		state.WantMail = scope.HasScope(ScopeGmailReadonly)
		state.WantCalendarWrite = state.WantCalendarWrite || scope.HasScope(ScopeCalendarEventsOwned)
		original := sha256.Sum256([]byte(existing.GoogleSubject))
		state.ExpectedGoogleAccount = original[:]
		state.Generation = existing.Generation
	}
	target, expires, err := s.createGoogleAuthorization(ctx, state, s.now())
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "calendar connection unavailable")
		return
	}
	c.Header("Cache-Control", "no-store")
	c.JSON(http.StatusOK, gin.H{"authorization_url": target, "expires_at": expires.UTC().Format(time.RFC3339)})
}
