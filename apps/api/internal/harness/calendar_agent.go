package harness

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"regexp"
	"strings"
	"time"
	"unicode"

	"github.com/getyak/solo-compass/api/internal/travel"
	"github.com/gin-gonic/gin"
)

const (
	calendarAgentPath    = "/a2a/calendar-coordination"
	calendarAgentCard    = calendarAgentPath + "/.well-known/agent-card.json"
	calendarAgentPurpose = "calendar-coordination-agent"
	calendarAgentPrefix  = "car1_"
	calendarAgentMaxAge  = 30 * time.Minute
)

var calendarAgentRequestID = regexp.MustCompile(`^calcoord_[a-f0-9]{32}$`)

type calendarAgentScope struct {
	Owner   string `json:"owner"`
	Request string `json:"request"`
	Expires int64  `json:"expires"`
}

func (s *Server) registerCalendarAgent(router *gin.Engine, owner *gin.RouterGroup, service *travel.Service, origin string) {
	const path = "/calendar/coordination/:id/agent-connection"
	owner.POST(path, func(c *gin.Context) { s.issueCalendarAgentGrant(c, service, origin) })
	owner.DELETE(path, func(c *gin.Context) { s.revokeCalendarAgentGrant(c, service) })

	public := router.Group(calendarAgentPath, func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
		c.Header("X-Content-Type-Options", "nosniff")
		if c.GetHeader("Origin") != "" {
			c.AbortWithStatus(http.StatusForbidden)
			return
		}
		c.Next()
	})
	public.GET("/.well-known/agent-card.json", func(c *gin.Context) {
		c.JSON(http.StatusOK, gin.H{
			"name": "Roamorrow Calendar Coordination", "version": "1.0.0",
			"description":  "Read the approved common slot and two booking states for one calendar coordination.",
			"capabilities": gin.H{"streaming": false},
			"supportedInterfaces": []gin.H{{"url": origin + calendarAgentPath,
				"protocolBinding": "HTTP+JSON", "protocolVersion": "1.0"}},
			"defaultInputModes":  []string{"text/plain"},
			"defaultOutputModes": []string{"text/plain"},
			"securitySchemes": gin.H{
				"calendarGrant": gin.H{"httpAuthSecurityScheme": gin.H{"scheme": "Bearer"}},
			},
			"securityRequirements": []gin.H{{"schemes": gin.H{"calendarGrant": gin.H{"scopes": []string{}}}}},
			"skills": []gin.H{{
				"id": "calendar-coordination-status", "name": "Coordination status",
				"description": "Read the linked invitation's common slot and each participant's verified booking status.",
				"tags":        []string{"calendar", "coordination"},
				"examples":    []string{"Is the half-hour arranged on both calendars?"},
			}},
		})
	})
	ingress := NewLimiter(120, 4, 16)
	reads := NewLimiter(24, 2, 8)
	public.POST("/message:send", func(c *gin.Context) { s.readCalendarAgent(c, service, ingress, reads) })
}

func (s *Server) issueCalendarAgentGrant(c *gin.Context, service *travel.Service, origin string) {
	identity, _ := IdentityFrom(c)
	id := c.Param("id")
	var request struct {
		AllowStatus bool `json:"allowStatus"`
	}
	if !calendarAgentRequestID.MatchString(id) || len(identity.ID) > 128 ||
		decodeStrict(c, &request, 2048) != nil || !request.AllowStatus {
		failJSON(c, http.StatusBadRequest, "explicit calendar Agent status selection required")
		return
	}
	release, err := s.limiter.acquire(identity.ID, "\x00calendar-agent-grant:"+identity.ID, 6)
	if err != nil {
		c.Header("Retry-After", "60")
		failJSON(c, http.StatusTooManyRequests, "rate limit exceeded")
		return
	}
	defer release()
	deadline := s.now().Add(calendarAgentMaxAge).Truncate(time.Second)
	scope, err := json.Marshal(calendarAgentScope{Owner: identity.ID, Request: id, Expires: deadline.Unix()})
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "could not issue calendar Agent grant")
		return
	}
	sealed, err := s.crypto.SealToken("", calendarAgentPurpose, scope)
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "could not issue calendar Agent grant")
		return
	}
	token := calendarAgentPrefix + base64.RawURLEncoding.EncodeToString(sealed)
	expiry, err := service.SetCoordinationAgentGrant(c.Request.Context(), identity.ID, id, sha256.Sum256([]byte(token)), deadline)
	if err != nil {
		writeCalendarAgentGrantError(c, err)
		return
	}
	c.Header("Cache-Control", "no-store")
	c.JSON(http.StatusCreated, gin.H{"cardURL": origin + calendarAgentCard, "token": token, "expiresAt": expiry})
}

func (s *Server) revokeCalendarAgentGrant(c *gin.Context, service *travel.Service) {
	identity, _ := IdentityFrom(c)
	id := c.Param("id")
	if !calendarAgentRequestID.MatchString(id) {
		failJSON(c, http.StatusNotFound, "calendar coordination unavailable")
		return
	}
	release, err := s.limiter.acquire(identity.ID, "\x00calendar-agent-revoke:"+identity.ID, 12)
	if err != nil {
		c.Header("Retry-After", "60")
		failJSON(c, http.StatusTooManyRequests, "rate limit exceeded")
		return
	}
	defer release()
	if err := service.RevokeCoordinationAgentGrant(c.Request.Context(), identity.ID, id); err != nil {
		writeCalendarAgentGrantError(c, err)
		return
	}
	c.Header("Cache-Control", "no-store")
	c.JSON(http.StatusOK, gin.H{"revoked": true})
}

func writeCalendarAgentGrantError(c *gin.Context, err error) {
	switch {
	case errors.Is(err, travel.ErrNotFound):
		failJSON(c, http.StatusNotFound, "calendar coordination unavailable")
	case errors.Is(err, travel.ErrProposalExpired):
		failJSON(c, http.StatusConflict, "calendar coordination has expired")
	default:
		failJSON(c, http.StatusServiceUnavailable, "calendar Agent access unavailable")
	}
}

func (s *Server) readCalendarAgent(c *gin.Context, service *travel.Service, ingress, reads *Limiter) {
	version := c.GetHeader("A2A-Version")
	if version == "" {
		version = c.Query("A2A-Version")
	}
	if version != "1.0" {
		failJSON(c, http.StatusBadRequest, "A2A-Version must be 1.0")
		return
	}
	token, hasBearer := strings.CutPrefix(c.GetHeader("Authorization"), "Bearer ")
	if !hasBearer {
		denyCalendarAgent(c)
		return
	}
	scope, ok := s.openCalendarAgentScope(token)
	if !ok {
		denyCalendarAgent(c)
		return
	}
	digest := sha256.Sum256([]byte(token))
	// A bounded set of credential-derived ingress buckets protects the
	// preflight without charging invalid requests to a shared proxy IP.
	releaseIngress, err := ingress.Acquire(base64.RawURLEncoding.EncodeToString(digest[:1]))
	if err != nil {
		c.Header("Retry-After", "60")
		failJSON(c, http.StatusTooManyRequests, "rate limit exceeded")
		return
	}
	leaseErr := service.CheckCoordinationAgentGrant(c.Request.Context(), scope.Owner, scope.Request, digest)
	releaseIngress()
	if leaseErr != nil {
		denyCalendarAgent(c)
		return
	}
	var request a2aSendRequest
	if decodeStrict(c, &request, maxBodyJSON) != nil || len(request.Configuration.PushNotification) != 0 {
		failJSON(c, http.StatusBadRequest, "invalid Agent message")
		return
	}
	text := personalA2AText(request.Message)
	if text == "" {
		failJSON(c, http.StatusBadRequest, "send a single text request")
		return
	}
	release, err := reads.Acquire(scope.Owner)
	if err != nil {
		c.Header("Retry-After", "60")
		failJSON(c, http.StatusTooManyRequests, "rate limit exceeded")
		return
	}
	defer release()
	status, err := service.ReadCoordinationForAgent(c.Request.Context(), scope.Owner, scope.Request, digest)
	if errors.Is(err, travel.ErrPermissionRequired) {
		denyCalendarAgent(c)
		return
	}
	if errors.Is(err, travel.ErrVersionConflict) {
		failJSON(c, http.StatusConflict, "calendar coordination changed, check again")
		return
	}
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "calendar status unavailable")
		return
	}
	message, err := randomToken(24)
	if err != nil {
		failJSON(c, http.StatusServiceUnavailable, "calendar status unavailable")
		return
	}
	c.JSON(http.StatusOK, gin.H{"message": gin.H{
		"messageId": message, "role": "ROLE_AGENT",
		"parts": []gin.H{{"text": calendarAgentSummary(status, strings.ContainsFunc(text, func(value rune) bool { return unicode.Is(unicode.Han, value) }))}},
	}})
}

func (s *Server) openCalendarAgentScope(token string) (calendarAgentScope, bool) {
	var scope calendarAgentScope
	raw, ok := strings.CutPrefix(token, calendarAgentPrefix)
	if !ok || len(raw) > 512 {
		return scope, false
	}
	sealed, err := base64.RawURLEncoding.Strict().DecodeString(raw)
	if err != nil {
		return scope, false
	}
	input, err := s.crypto.OpenToken("", calendarAgentPurpose, sealed)
	if err != nil || json.Unmarshal(input, &scope) != nil || scope.Owner == "" || len(scope.Owner) > 128 ||
		!calendarAgentRequestID.MatchString(scope.Request) || s.now().Unix() >= scope.Expires {
		return calendarAgentScope{}, false
	}
	return scope, true
}

func denyCalendarAgent(c *gin.Context) {
	c.Header("WWW-Authenticate", "Bearer")
	failJSON(c, http.StatusUnauthorized, "valid calendar Agent grant required")
}

func calendarAgentSummary(status travel.CoordinationStatus, chinese bool) string {
	var slot string
	if status.Slot != nil {
		// Render the approved slot's original timezone and keep the date on
		// both endpoints so midnight and DST boundaries remain unambiguous.
		from, err := time.Parse(time.RFC3339Nano, status.Slot.Start)
		to, endErr := time.Parse(time.RFC3339Nano, status.Slot.End)
		location, zoneErr := time.LoadLocation(status.Range.Timezone)
		if err == nil && endErr == nil && zoneErr == nil {
			slot = from.In(location).Format(time.RFC3339) + " – " + to.In(location).Format(time.RFC3339) + " (" + location.String() + ")"
		}
	}
	if chinese {
		return calendarAgentChinese(status, slot)
	}
	heading := "Availability: " + calendarAgentStage(status.State, false)
	if slot != "" {
		heading = "Common 30-minute slot: " + slot
	}
	if status.YourBooking == "booked" && status.PeerBooking == "booked" {
		heading += "\nBoth calendar writes have verified receipts."
	}
	return heading + "\nConnected calendar: " + calendarAgentBooking(status.YourBooking, false) +
		"\nOther calendar: " + calendarAgentBooking(status.PeerBooking, false)
}

func calendarAgentChinese(status travel.CoordinationStatus, slot string) string {
	heading := "忙闲状态：" + calendarAgentStage(status.State, true)
	if slot != "" {
		heading = "共同空闲的 30 分钟：" + slot
	}
	if status.YourBooking == "booked" && status.PeerBooking == "booked" {
		heading += "\n双方的日历写入均已核实。"
	}
	return heading + "\n此连接的日历：" + calendarAgentBooking(status.YourBooking, true) +
		"\n另一方日历：" + calendarAgentBooking(status.PeerBooking, true)
}

func calendarAgentStage(state string, chinese bool) string {
	var en, zh string
	switch state {
	case "awaiting_your_availability":
		en, zh = "waiting for the connected account to share", "等待此连接的账号共享忙闲"
	case "awaiting_peer":
		en, zh = "waiting for the other account to share", "等待另一方共享忙闲"
	case "no_slot":
		en, zh = "no shared half-hour in the approved range", "授权范围内没有共同空闲的半小时"
	default:
		en, zh = "needs a fresh availability check", "需要重新核对忙闲"
	}
	if chinese {
		return zh
	}
	return en
}

func calendarAgentBooking(state string, chinese bool) string {
	var en, zh string
	switch state {
	case "booked":
		en, zh = "written and verified", "已写入并核实"
	case "failed":
		en, zh = "write failed", "写入失败"
	case "unverified":
		en, zh = "write outcome needs verification", "写入结果待核查"
	default:
		en, zh = "awaiting personal confirmation", "待本人确认"
	}
	if chinese {
		return zh
	}
	return en
}
