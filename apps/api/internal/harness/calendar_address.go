package harness

import (
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"time"

	"github.com/getyak/solo-compass/api/internal/travel"
	"github.com/gin-gonic/gin"
)

const (
	calendarAddressPrefix  = "ca1_"
	calendarAddressTTL     = 24 * time.Hour
	calendarAddressPurpose = "calendar-coordination-address"
)

type calendarAddress struct {
	Owner     string `json:"owner"`
	ExpiresAt int64  `json:"expiresAt"`
}

func (s *Server) handleCalendarAddress(c *gin.Context) {
	identity, ok := IdentityFrom(c)
	if !ok {
		c.AbortWithStatus(http.StatusUnauthorized)
		return
	}
	if s.crypto == nil || len(identity.ID) > 128 {
		failJSON(c, http.StatusServiceUnavailable, "calendar address unavailable")
		return
	}
	release, err := s.limiter.acquire(identity.ID, "\x00calendar-address:"+identity.ID, 6)
	if err != nil {
		c.Header("Retry-After", "60")
		failJSON(c, http.StatusTooManyRequests, "rate limit exceeded")
		return
	}
	defer release()
	expiry := s.now().Add(calendarAddressTTL).Truncate(time.Second)
	input, err := json.Marshal(calendarAddress{Owner: identity.ID, ExpiresAt: expiry.Unix()})
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "calendar address unavailable")
		return
	}
	sealed, err := s.crypto.SealToken("", calendarAddressPurpose, input)
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "calendar address unavailable")
		return
	}
	c.Header("Cache-Control", "no-store")
	c.JSON(http.StatusOK, gin.H{
		"address":   calendarAddressPrefix + base64.RawURLEncoding.EncodeToString(sealed),
		"expiresAt": expiry,
	})
}

func (s *Server) resolveCalendarAddress(address string) (string, error) {
	raw, ok := strings.CutPrefix(address, calendarAddressPrefix)
	if !ok || len(raw) > 320 || s.crypto == nil {
		return "", travel.ErrInvalidArguments
	}
	sealed, err := base64.RawURLEncoding.Strict().DecodeString(raw)
	if err != nil {
		return "", travel.ErrInvalidArguments
	}
	input, err := s.crypto.OpenToken("", calendarAddressPurpose, sealed)
	var peer calendarAddress
	if err != nil || json.Unmarshal(input, &peer) != nil || peer.Owner == "" {
		return "", travel.ErrInvalidArguments
	}
	if s.now().Unix() >= peer.ExpiresAt {
		return peer.Owner, travel.ErrProposalExpired
	}
	return peer.Owner, nil
}
