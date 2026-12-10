package harness

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
	"github.com/gin-gonic/gin"
)

const briefLease = 90 * time.Second

var briefUUID = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
var briefDeviceToken = regexp.MustCompile(`^[0-9a-f]{32,256}$`)

type dailyBriefPersistence interface {
	ListSchedules(context.Context, string) ([]dailybrief.Schedule, error)
	SaveSchedule(context.Context, string, string, int64, dailybrief.Settings, time.Time) (dailybrief.Schedule, error)
	DeleteSchedule(context.Context, string, string, int64, time.Time) error
	GetReport(context.Context, string, string) (dailybrief.Report, error)
	ListReports(context.Context, string, int) ([]dailybrief.Report, error)
	SaveManualReport(context.Context, string, string, string, string, string, bool, int64, json.RawMessage, time.Time) (dailybrief.Report, error)
	FootprintEpoch(context.Context, string) (int64, error)
	ClaimDue(context.Context, time.Time, time.Duration) (*dailybrief.Occurrence, error)
	Complete(context.Context, dailybrief.Occurrence, json.RawMessage, time.Time) (dailybrief.Report, error)
	Retry(context.Context, dailybrief.Occurrence, time.Time, time.Time) error
	PutDevice(context.Context, string, string, string, string, bool, time.Time) error
	ClaimDelivery(context.Context, time.Time, time.Duration) (*dailybrief.Delivery, error)
	DeliveryActive(context.Context, dailybrief.Delivery, time.Time) (bool, error)
	FinishDelivery(context.Context, dailybrief.Delivery, string, time.Time, *time.Time) error
	DisableDeviceToken(context.Context, dailybrief.Delivery, time.Time) error
}

type dailyBriefService struct {
	store dailyBriefPersistence
	now   func() time.Time
	build func(context.Context, string, string, string, string, bool) (json.RawMessage, error)
	push  func(context.Context, dailybrief.Delivery) briefPushOutcome
}

func (s *Server) initDailyBrief() {
	if !s.cfg.DailyBriefEnabled || s.domainDB == nil {
		return
	}
	s.dailyBriefCafes = newDailyBriefCafeSource(
		s.cfg.DailyBriefOverpassURL, s.cfg.DailyBriefOverpassFallbackURL, s.cfg.DailyBriefOverpassFallbackDestinations,
	)
	s.dailyBriefRanker = newDailyBriefWorker(s.cfg.DailyBriefWorkerURL, s.cfg.DailyBriefWorkerToken)
	service := &dailyBriefService{
		store: dailybrief.Store{DB: s.domainDB},
		now:   func() time.Time { return s.now().UTC() },
		build: func(ctx context.Context, owner, date, zone, destination string, include bool) (json.RawMessage, error) {
			return s.buildDailyBrief(ctx, s.domainDB, owner, date, zone, destination, include)
		},
	}
	if sender := newBriefAPNs(s.cfg); sender != nil {
		service.push = sender.send
	}
	s.dailyBrief = service
}

func (s *Server) registerDailyBrief(r *gin.Engine) {
	run := r.Group("/v1/agent/daily-brief", s.AuthMiddleware, func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
	})
	run.GET("/capabilities", func(c *gin.Context) {
		c.JSON(http.StatusOK, gin.H{
			"available": s.dailyBrief != nil,
			"push":      s.dailyBrief != nil && s.dailyBrief.push != nil,
			"cafes":     s.dailyBriefCafes != nil,
			"worker":    s.dailyBriefRanker != nil,
		})
	})
	run.Use(func(c *gin.Context) {
		if s.dailyBrief == nil {
			c.AbortWithStatusJSON(http.StatusServiceUnavailable, gin.H{"error": "daily brief unavailable"})
		}
	})
	run.GET("/schedules", s.listBriefSchedules)
	run.PUT("/schedules/:id", s.putBriefSchedule)
	run.DELETE("/schedules/:id", s.deleteBriefSchedule)
	run.GET("/reports", s.listBriefReports)
	run.GET("/reports/:id", s.getBriefReport)
	run.POST("/reports", s.createBriefReport)
	run.PUT("/devices/:id", s.putBriefDevice)
}

func dailyBriefError(c *gin.Context, err error) {
	switch {
	case errors.Is(err, dailybrief.ErrInvalid):
		failJSON(c, http.StatusBadRequest, "invalid daily brief request")
	case errors.Is(err, dailybrief.ErrNotFound):
		failJSON(c, http.StatusNotFound, "daily brief not found")
	case errors.Is(err, dailybrief.ErrConflict), errors.Is(err, dailybrief.ErrStale):
		failJSON(c, http.StatusConflict, "daily brief changed")
	default:
		failJSON(c, http.StatusServiceUnavailable, "daily brief unavailable")
	}
}

func (s *Server) listBriefSchedules(c *gin.Context) {
	owner, _ := IdentityFrom(c)
	items, err := s.dailyBrief.store.ListSchedules(c.Request.Context(), owner.ID)
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	if items == nil {
		items = []dailybrief.Schedule{}
	}
	c.JSON(http.StatusOK, gin.H{"schedules": items})
}

func (s *Server) putBriefSchedule(c *gin.Context) {
	var body struct {
		ExpectedRevision  *int64 `json:"expectedRevision"`
		LocalTime         string `json:"localTime"`
		TimeZone          string `json:"timeZone"`
		Destination       string `json:"destination"`
		IncludeFootprints *bool  `json:"includeFootprints"`
		Notify            *bool  `json:"notify"`
		Enabled           *bool  `json:"enabled"`
	}
	id := c.Param("id")
	if decodeStrict(c, &body, 8<<10) != nil || !briefUUID.MatchString(id) ||
		body.ExpectedRevision == nil || *body.ExpectedRevision < 0 || body.IncludeFootprints == nil ||
		body.Notify == nil || body.Enabled == nil {
		dailyBriefError(c, dailybrief.ErrInvalid)
		return
	}
	owner, _ := IdentityFrom(c)
	settings := dailybrief.Settings{
		LocalTime: body.LocalTime, TimeZone: body.TimeZone, Destination: strings.TrimSpace(body.Destination),
		IncludeFootprints: *body.IncludeFootprints, Notify: *body.Notify, Enabled: *body.Enabled,
	}
	schedule, err := s.dailyBrief.store.SaveSchedule(c.Request.Context(), owner.ID, id, *body.ExpectedRevision, settings, s.dailyBrief.now())
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	c.JSON(http.StatusOK, schedule)
}

func (s *Server) deleteBriefSchedule(c *gin.Context) {
	id := c.Param("id")
	revision, err := strconv.ParseInt(c.Query("expectedRevision"), 10, 64)
	if !briefUUID.MatchString(id) || err != nil || revision < 1 {
		dailyBriefError(c, dailybrief.ErrInvalid)
		return
	}
	owner, _ := IdentityFrom(c)
	if err := s.dailyBrief.store.DeleteSchedule(c.Request.Context(), owner.ID, id, revision, s.dailyBrief.now()); err != nil {
		dailyBriefError(c, err)
		return
	}
	c.Status(http.StatusNoContent)
}

func (s *Server) listBriefReports(c *gin.Context) {
	owner, _ := IdentityFrom(c)
	reports, err := s.dailyBrief.store.ListReports(c.Request.Context(), owner.ID, 20)
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	if reports == nil {
		reports = []dailybrief.Report{}
	}
	c.JSON(http.StatusOK, gin.H{"reports": reports})
}

func (s *Server) getBriefReport(c *gin.Context) {
	id := c.Param("id")
	if !briefUUID.MatchString(id) {
		dailyBriefError(c, dailybrief.ErrInvalid)
		return
	}
	owner, _ := IdentityFrom(c)
	report, err := s.dailyBrief.store.GetReport(c.Request.Context(), owner.ID, id)
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	c.JSON(http.StatusOK, report)
}

func (s *Server) createBriefReport(c *gin.Context) {
	var body struct {
		RequestID         string `json:"requestId"`
		TimeZone          string `json:"timeZone"`
		Destination       string `json:"destination"`
		IncludeFootprints *bool  `json:"includeFootprints"`
	}
	if decodeStrict(c, &body, 8<<10) != nil {
		dailyBriefError(c, dailybrief.ErrInvalid)
		return
	}
	body.RequestID = strings.ToLower(body.RequestID)
	if !briefUUID.MatchString(body.RequestID) || body.IncludeFootprints == nil {
		dailyBriefError(c, dailybrief.ErrInvalid)
		return
	}
	body.Destination = strings.TrimSpace(body.Destination)
	location, err := time.LoadLocation(body.TimeZone)
	if err != nil || body.TimeZone == "" || body.TimeZone == "Local" || len(body.TimeZone) > 80 ||
		utf8.RuneCountInString(body.Destination) > 100 || strings.ContainsAny(body.Destination, "\r\n\x00") {
		dailyBriefError(c, dailybrief.ErrInvalid)
		return
	}
	owner, _ := IdentityFrom(c)
	release, err := s.limiter.Acquire(owner.ID)
	if err != nil {
		c.Header("Retry-After", "60")
		failJSON(c, http.StatusTooManyRequests, "daily brief rate limit")
		return
	}
	defer release()
	ctx, cancel := context.WithTimeout(c.Request.Context(), 50*time.Second)
	defer cancel()
	service := s.dailyBrief
	now := service.now()
	date := now.In(location).Format(time.DateOnly)
	var epoch int64
	if *body.IncludeFootprints {
		epoch, err = service.store.FootprintEpoch(ctx, owner.ID)
		if err != nil {
			dailyBriefError(c, err)
			return
		}
	}
	content, err := service.build(ctx, owner.ID, date, body.TimeZone, body.Destination, *body.IncludeFootprints)
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	report, err := service.store.SaveManualReport(ctx, owner.ID, body.RequestID, date, body.TimeZone, body.Destination, *body.IncludeFootprints, epoch, content, now)
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	c.JSON(http.StatusOK, report)
}

func (s *Server) putBriefDevice(c *gin.Context) {
	var body struct {
		Token       string `json:"token"`
		Environment string `json:"environment"`
		Enabled     *bool  `json:"enabled"`
	}
	id := c.Param("id")
	if decodeStrict(c, &body, 4<<10) != nil || !briefUUID.MatchString(id) || body.Enabled == nil {
		dailyBriefError(c, dailybrief.ErrInvalid)
		return
	}
	if !*body.Enabled && body.Environment == "" {
		body.Environment = "production"
	}
	if (body.Environment != "production" && body.Environment != "development") ||
		(*body.Enabled && (!briefDeviceToken.MatchString(body.Token) || len(body.Token)%2 != 0)) {
		dailyBriefError(c, dailybrief.ErrInvalid)
		return
	}
	if *body.Enabled && s.dailyBrief.push == nil {
		failJSON(c, http.StatusServiceUnavailable, "daily brief push unavailable")
		return
	}
	owner, _ := IdentityFrom(c)
	if err := s.dailyBrief.store.PutDevice(c.Request.Context(), owner.ID, id, body.Token, body.Environment, *body.Enabled, s.dailyBrief.now()); err != nil {
		dailyBriefError(c, err)
		return
	}
	c.Status(http.StatusNoContent)
}

// RunDailyBrief starts bounded workers after the existing database migrations.
// PostgreSQL owns claims and retries across instances and restarts.
func (s *Server) RunDailyBrief(ctx context.Context) {
	service := s.dailyBrief
	if service == nil {
		return
	}
	if service.push != nil {
		go briefPoll(ctx, "delivery", 3*time.Second, service.deliver)
	}
	briefPoll(ctx, "generation", 5*time.Second, service.generate)
}

func briefPoll(ctx context.Context, operation string, interval time.Duration, poll func(context.Context) error) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for ctx.Err() == nil {
		if err := poll(ctx); err != nil && ctx.Err() == nil && !errors.Is(err, dailybrief.ErrStale) {
			log.Printf("daily brief %s poll could not complete", operation)
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (s *dailyBriefService) generate(ctx context.Context) error {
	occ, err := s.store.ClaimDue(ctx, s.now(), briefLease)
	if err != nil || occ == nil {
		return err
	}
	buildContext, cancel := context.WithTimeout(ctx, 50*time.Second)
	content, buildErr := s.build(buildContext, occ.OwnerID, occ.LocalDate, occ.Schedule.TimeZone, occ.Schedule.Destination, occ.Schedule.IncludeFootprints)
	cancel()
	now := s.now()
	if buildErr != nil {
		if err := s.store.Retry(ctx, *occ, now, now.Add(time.Minute)); err != nil {
			return err
		}
		return buildErr
	}
	_, err = s.store.Complete(ctx, *occ, content, now)
	return err
}

func (s *dailyBriefService) deliver(ctx context.Context) error {
	now := s.now()
	delivery, err := s.store.ClaimDelivery(ctx, now, briefLease)
	if err != nil || delivery == nil {
		return err
	}
	now = s.now()
	active, err := s.store.DeliveryActive(ctx, *delivery, now)
	if err != nil {
		return err
	}
	now = s.now()
	if !active || !now.Before(delivery.ExpiresAt) {
		return s.store.FinishDelivery(ctx, *delivery, dailybrief.DeliverySkipped, now, nil)
	}
	sendContext, cancel := context.WithTimeout(ctx, delivery.ExpiresAt.Sub(now))
	outcome := s.push(sendContext, *delivery)
	cancel()
	now = s.now()
	var retryAt *time.Time
	if outcome.state == dailybrief.DeliveryPending {
		retry := now.Add(time.Duration(delivery.Attempt+1) * time.Minute)
		if delivery.Attempt < 4 && retry.Before(delivery.ExpiresAt) {
			retryAt = &retry
		} else {
			outcome.state = dailybrief.DeliveryFailed
		}
	}
	if outcome.invalidToken {
		if err := s.store.DisableDeviceToken(ctx, *delivery, now); err != nil {
			return err
		}
	}
	return s.store.FinishDelivery(ctx, *delivery, outcome.state, now, retryAt)
}
