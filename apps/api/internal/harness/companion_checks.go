package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
	"github.com/gin-gonic/gin"
)

// The user owns the rule. A model may move its next observation, never rewrite
// the original recurrence, audience, permissions or explicit reminder.
type checkRule struct {
	ID           string     `json:"id"`
	Conversation string     `json:"conversation"`
	Revision     int64      `json:"revision"`
	Goal         string     `json:"goal"`
	Mode         string     `json:"mode"` // once, daily, interval or journey
	Zone         string     `json:"zone"`
	Clock        string     `json:"clock"`
	Minutes      int        `json:"minutes"`
	At           *time.Time `json:"at,omitempty"`
	Enabled      bool       `json:"enabled"`
	Notify       bool       `json:"notify"`
	Routes       bool       `json:"routes"`
	// Older clients granted access to saved routes only. Never turn that
	// grant into permission to disclose labels to an external provider.
	TravelTime bool `json:"travelTime"`
	Regions    bool `json:"regions"`
	Nearby     bool `json:"nearby"`
	Calendar   bool `json:"calendar"`
	// Web authorizes looking up what public sources say about a place the
	// traveler named. It is a separate promise from Routes: it sends two
	// public labels and a fixed topic to a web search provider.
	Web      bool   `json:"web"`
	Reminder bool   `json:"reminder"`
	Locale   string `json:"locale"`
}
type checkRegion struct {
	City    string `json:"city,omitempty"`
	Country string `json:"country,omitempty"`
	Zone    string `json:"zone,omitempty"`
}
type checkObservation struct {
	Region      *checkRegion `json:"region,omitempty"`
	Source      string       `json:"source,omitempty"`
	Suggestions []string     `json:"suggestions,omitempty"`
	Stage       string       `json:"stage"`
	Start       time.Time    `json:"start"`
	Observed    time.Time    `json:"observed"`
}
type checkState struct {
	Granted   time.Time `json:"granted"`
	Reference time.Time `json:"referenceTime"`
	Previous  string    `json:"previousMessage,omitempty"`
	// A model rewrite must not authorize new provider inputs on the next run.
	ModelGoal bool `json:"modelGoal,omitempty"`
	// Earlier feedback belongs to a different goal or activation.
	GoalRevision int64 `json:"goalRevision,omitempty"`
	checkRule
	Next   *time.Time `json:"next,omitempty"`
	Base   *time.Time `json:"base,omitempty"`
	Last   string     `json:"last,omitempty"`
	LastAt *time.Time `json:"lastAt,omitempty"`
	// Failures counts consecutive runs that could not reach a decision. It
	// drives the retry spacing and is cleared by the next real decision.
	Failures int `json:"failures,omitempty"`
	// Undecidable counts the runs where the model did answer and its answer
	// could not be used. Unlike Failures it ignores an unreachable model: an
	// outage says nothing about this check, so it must never be the reason
	// to stop checking it.
	Undecidable         int               `json:"undecidable,omitempty"`
	PreviousObservation *checkObservation `json:"previousObservation,omitempty"`
	Observation         *checkObservation `json:"observation,omitempty"`
	Waiting             bool              `json:"waiting,omitempty"`
	// Resolved marks a discretionary check the agent retired because the
	// traveler's own words made its goal done or untrue. It is reversible.
	Resolved   *time.Time `json:"resolved,omitempty"`
	Resolution string     `json:"resolution,omitempty"`
	// MutedUntil is the traveler's own "not today". While it holds, a
	// discretionary check may still write to the conversation but never
	// raises an alert. A fixed reminder is unaffected.
	MutedUntil *time.Time `json:"mutedUntil,omitempty"`
}
type checkResult struct {
	ID     string    `json:"id"`
	Check  string    `json:"checkId"`
	Text   string    `json:"text"`
	Notify bool      `json:"notify"`
	At     time.Time `json:"at"`
	// Delivery says why an alert did or did not reach a device, so a note
	// that only landed in the conversation can explain itself.
	Delivery string `json:"delivery,omitempty"`
}
type checkFeed struct {
	History  []checkHistory `json:"history,omitempty"`
	Items    []checkState   `json:"items"`
	Messages []checkResult  `json:"messages"`
}

func (r checkRule) first(now time.Time) (*time.Time, error) {
	if !dailybrief.ValidID(r.ID) || !dailybrief.ValidID(r.Conversation) || strings.TrimSpace(r.Goal) == "" || len([]rune(r.Goal)) > 1200 || len(r.Locale) > 64 || r.Revision < 0 || r.Reminder && r.Mode != "once" {
		return nil, dailybrief.ErrInvalid
	}
	if r.Zone == "" || r.Zone == "Local" || len(r.Zone) > 64 {
		return nil, dailybrief.ErrInvalid
	}
	if _, err := time.LoadLocation(r.Zone); err != nil {
		return nil, dailybrief.ErrInvalid
	}
	var next time.Time
	switch r.Mode {
	case "daily":
		var err error
		next, err = dailybrief.NextRunAt(dailybrief.Settings{LocalTime: r.Clock, TimeZone: r.Zone}, now)
		if err != nil {
			return nil, err
		}
	case "interval":
		if r.Minutes < 1 || r.Minutes > 525600 {
			return nil, dailybrief.ErrInvalid
		}
		next = now.Add(time.Duration(r.Minutes) * time.Minute)
	case "once":
		if r.At == nil || r.Enabled && !r.At.After(now) {
			return nil, dailybrief.ErrInvalid
		}
		next = r.At.UTC()
	case "journey":
		return nil, nil
	default:
		return nil, dailybrief.ErrInvalid
	}
	if !r.Enabled {
		return nil, nil
	}
	return &next, nil
}
func (s *Server) sealCheck(owner string, item checkState) ([]byte, error) {
	raw, err := json.Marshal(item)
	if err != nil {
		return nil, err
	}
	return s.crypto.Seal(TokenAAD(owner, "check/"+item.ID), raw)
}
func (s *Server) openCheck(owner, id string, data []byte) (item checkState, err error) {
	raw, err := s.crypto.Open(TokenAAD(owner, "check/"+id), data)
	if err != nil {
		return item, err
	}
	err = json.Unmarshal(raw, &item)
	return
}
func (s *Server) saveCheck(ctx context.Context, owner string, r checkRule) (checkState, error) {
	r.ID = strings.ToLower(r.ID)
	r.Conversation = strings.ToLower(r.Conversation)
	next, err := r.first(s.now())
	if err != nil {
		return checkState{}, err
	}
	now := s.now()
	item := checkState{Granted: now.UTC().Truncate(time.Second), Reference: now, checkRule: r, Next: next, Base: next}
	db, err := beginCompanionWrite(ctx, s.companionRuns.postgres, owner)
	if err != nil {
		return checkState{}, err
	}
	defer db.Rollback()
	if r.Revision != 0 {
		// An edit must not make the companion forget. The real state is
		// read back under the same lock the write takes, so nothing is
		// ever written on top of what changed in between.
		var sealed []byte
		err = db.QueryRowContext(ctx, `SELECT settings_enc FROM harness.companion_checks
 WHERE owner_id=$1 AND id=$2 AND conversation_id=$3 AND revision=$4 FOR UPDATE`, owner, r.ID, r.Conversation, r.Revision).Scan(&sealed)
		if errors.Is(err, sql.ErrNoRows) {
			return checkState{}, dailybrief.ErrConflict
		}
		if err != nil {
			return checkState{}, err
		}
		before, err := s.openCheck(owner, r.ID, sealed)
		if err != nil {
			return checkState{}, err
		}
		carryCheckState(&item, before)
	}
	item.Revision++
	blob, err := s.sealCheck(owner, item)
	if err != nil {
		return checkState{}, err
	}
	var result sql.Result
	if r.Revision == 0 {
		result, err = db.ExecContext(ctx, `INSERT INTO harness.companion_checks(owner_id,id,conversation_id,revision,settings_enc,due)
 VALUES($1,$2,$3,1,$4,$5) ON CONFLICT DO NOTHING`, owner, r.ID, r.Conversation, blob, next)
	} else {
		result, err = db.ExecContext(ctx, `UPDATE harness.companion_checks SET revision=revision+1,settings_enc=$4,due=$5,lease=NULL,leased_until=NULL
 WHERE owner_id=$1 AND id=$2 AND conversation_id=$3 AND revision=$6`, owner, r.ID, r.Conversation, blob, next, r.Revision)
	}
	if err != nil {
		return checkState{}, err
	}
	if n, _ := result.RowsAffected(); n != 1 {
		return checkState{}, dailybrief.ErrConflict
	}
	return item, db.Commit()
}

// carryCheckState keeps what an edit must not erase. The traveler owns the
// rule; everything else is what the companion already learned or was
// promised: the window its next wake-up reads the conversation from, the
// reference time its relative waits count from, the last thing it said, how
// often it failed, and the traveler's own "not today".
//
// A journey observation is deliberately not carried. An edited journey check
// must wake on fresh evidence, and a stale observation would make the next
// report look like a recheck of a transition that no longer exists, which
// silently swallows it.
func carryCheckState(item *checkState, before checkState) {
	item.GoalRevision = before.GoalRevision
	if item.Goal != before.Goal || (item.Enabled && !before.Enabled) {
		item.GoalRevision = before.Revision + 1
	}
	item.ModelGoal = before.ModelGoal && item.Goal == before.Goal
	item.Granted = before.Granted
	item.Reference = before.Reference
	item.Previous = before.Previous
	item.Last = before.Last
	item.LastAt = before.LastAt
	item.Failures = before.Failures
	item.Undecidable = before.Undecidable
	if item.Reminder {
		// A fixed reminder is the traveler's own promise and never carries
		// a "not today": turning a task into one must not inherit a mute
		// the app would offer to undo and the server would refuse to clear.
		item.MutedUntil = nil
	} else {
		item.MutedUntil = before.MutedUntil
	}
	if item.Enabled && !before.Enabled {
		// The traveler's own reopen: a check they turned back on starts
		// over instead of inheriting the runs that made it stop.
		item.Undecidable = 0
	}
	if !item.Enabled {
		// Still retired: keep when and why. Turning the task back on is the
		// traveler's own reopen and clears it.
		item.Resolved = before.Resolved
		item.Resolution = before.Resolution
	}
}
func (s *Server) checks(ctx context.Context, owner, conversation string) ([]checkState, error) {
	rows, err := s.companionRuns.postgres.db.QueryContext(ctx, `SELECT id::text,settings_enc FROM harness.companion_checks WHERE owner_id=$1 AND ($2='' OR conversation_id::text=$2) ORDER BY due NULLS LAST,id`, owner, conversation)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := []checkState{}
	for rows.Next() {
		var id string
		var blob []byte
		if err = rows.Scan(&id, &blob); err != nil {
			return nil, err
		}
		item, err := s.openCheck(owner, id, blob)
		if err != nil {
			return nil, err
		}
		items = append(items, item)
	}
	return items, rows.Err()
}
func (s *Server) checkFeed(ctx context.Context, owner, conversation string) (checkFeed, error) {
	items, err := s.checks(ctx, owner, conversation)
	f := checkFeed{Items: items, Messages: []checkResult{}}
	if err != nil {
		return f, err
	}
	f.History, _, err = s.checkHistory(ctx, owner, conversation, false)
	if err != nil {
		return f, err
	}
	rows, err := s.companionRuns.postgres.db.QueryContext(ctx, `SELECT c.conversation_id::text,r.id::text,r.check_id::text,r.outcome,r.occurred_at,m.text_enc,r.push_reason,
    r.local_reminder OR r.push_state NOT IN ('','failed') OR c.revision<>r.revision+1 FROM harness.companion_check_results r
 JOIN harness.companion_checks c ON c.owner_id=r.owner_id AND c.id=r.check_id
 JOIN harness.companion_messages m ON m.owner_id=c.owner_id AND m.conversation_id=c.conversation_id AND m.id=r.id
 WHERE r.owner_id=$1 AND ($2='' OR c.conversation_id::text=$2) AND NOT r.seen ORDER BY r.occurred_at LIMIT 50`, owner, conversation)
	if err != nil {
		return f, err
	}
	defer rows.Close()
	for rows.Next() {
		var v checkResult
		var origin, outcome string
		var localReminder bool
		var blob []byte
		if err = rows.Scan(&origin, &v.ID, &v.Check, &outcome, &v.At, &blob, &v.Delivery, &localReminder); err != nil {
			return f, err
		}
		raw, err := s.crypto.Open(companionMessageAAD(owner, origin, v.ID, "text"), blob)
		if err != nil {
			return f, err
		}
		v.Text = string(raw)
		v.Notify = !localReminder && outcome == "notify" && s.now().Sub(v.At) < 5*time.Minute
		f.Messages = append(f.Messages, v)
	}
	return f, rows.Err()
}
func (s *Server) registerChecks(r *gin.Engine) {
	g := r.Group("/v1/harness/companion-checks", s.AuthMiddleware, func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
		if !s.companionRuns.available() || !s.dshCompanionEnabled() {
			c.AbortWithStatus(http.StatusServiceUnavailable)
		}
	})
	g.PUT("/devices/:id", s.checkDevice)
	g.PUT("/activity", s.putCheckActivity)
	g.POST("/activity/unregister", s.dropCheckActivity)
	g.GET("/delivery", s.checkDeliveryStatus)
	g.PUT("/feedback/:id", s.putCheckFeedback)
	g.GET("", func(c *gin.Context) {
		id := strings.ToLower(c.Query("conversation"))
		if !dailybrief.ValidID(id) {
			c.AbortWithStatus(400)
			return
		}
		user, _ := IdentityFrom(c)
		// Only the authenticated first-party UI asks for the complete task list.
		// Agent tools and device observations stay bound to their original conversation.
		if c.Query("scope") == "account" {
			id = ""
		}
		f, err := s.checkFeed(c.Request.Context(), user.ID, id)
		if err != nil {
			dailyBriefError(c, err)
			return
		}
		c.JSON(200, f)
	})
	g.PUT("", func(c *gin.Context) {
		var r checkRule
		if decodeStrict(c, &r, 16<<10) != nil {
			c.AbortWithStatus(400)
			return
		}
		user, _ := IdentityFrom(c)
		v, err := s.saveCheck(c.Request.Context(), user.ID, r)
		if err != nil {
			dailyBriefError(c, err)
			return
		}
		c.JSON(200, v)
	})
	g.DELETE("/:id", func(c *gin.Context) {
		user, _ := IdentityFrom(c)
		var request struct {
			Revision int64 `json:"revision"`
		}
		if !dailybrief.ValidID(c.Param("id")) || decodeStrict(c, &request, 1024) != nil {
			c.AbortWithStatus(400)
			return
		}
		result, err := s.companionRuns.postgres.db.ExecContext(c.Request.Context(), `DELETE FROM harness.companion_checks WHERE owner_id=$1 AND id=$2 AND revision=$3`, user.ID, c.Param("id"), request.Revision)
		if err != nil {
			dailyBriefError(c, err)
			return
		}
		if n, _ := result.RowsAffected(); n != 1 {
			c.AbortWithStatus(409)
			return
		}
		c.Status(204)
	})
	g.POST("/seen/:id", func(c *gin.Context) {
		user, _ := IdentityFrom(c)
		if !dailybrief.ValidID(c.Param("id")) {
			c.AbortWithStatus(400)
			return
		}
		_, err := s.companionRuns.postgres.db.ExecContext(c.Request.Context(), `UPDATE harness.companion_check_results SET seen=TRUE WHERE owner_id=$1 AND id=$2`, user.ID, c.Param("id"))
		if err != nil {
			dailyBriefError(c, err)
			return
		}
		c.Status(204)
	})
	g.POST("/observe/:id", s.observeCheck)
	g.POST("/preview", s.previewCheck)
	g.POST("/unmute", s.unmuteChecks)
}

// How close two observation-triggered wake-ups may be. Observations inside
// this window still update the stored state; only the wake-up is deferred.
const checkObservationDebounce = time.Minute

func (s *Server) observeCheck(c *gin.Context) {
	var body struct {
		Revision int64 `json:"revision"`
		checkObservation
	}
	owner, _ := IdentityFrom(c)
	id := strings.ToLower(c.Param("id"))
	now := s.now()
	if !dailybrief.ValidID(id) || decodeStrict(c, &body, 2048) != nil || body.Observed.After(now.Add(time.Minute)) || now.Sub(body.Observed) > 2*time.Minute || body.Start.After(body.Observed) || body.Start.IsZero() {
		c.AbortWithStatus(400)
		return
	}
	switch body.Stage {
	case "walking", "stroll", "park", "cafe", "stop", "transit", "boat", "flight", "ended", "unknown":
	default:
		c.AbortWithStatus(400)
		return
	}
	ctx := c.Request.Context()
	db := s.companionRuns.postgres.db
	var blob []byte
	err := db.QueryRowContext(ctx, `SELECT settings_enc FROM harness.companion_checks WHERE owner_id=$1 AND id=$2 AND revision=$3`, owner.ID, id, body.Revision).Scan(&blob)
	if errors.Is(err, sql.ErrNoRows) {
		c.AbortWithStatus(409)
		return
	}
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	v, err := s.openCheck(owner.ID, id, blob)
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	if !v.Enabled || v.Mode != "journey" {
		c.AbortWithStatus(409)
		return
	}
	switch body.Source {
	case "", "activity", "visit", "location", "timezone":
	default:
		c.AbortWithStatus(400)
		return
	}
	if (body.Source == "visit" || body.Source == "location" || body.Source == "timezone") && (!v.Regions || body.Region == nil) {
		c.AbortWithStatus(400)
		return
	}
	if region := body.Region; region != nil {
		if !v.Regions || len([]rune(region.City)) > 100 || (region.Country != "" && (len(region.Country) != 2 || strings.Trim(region.Country, "ABCDEFGHIJKLMNOPQRSTUVWXYZ") != "")) || len(region.Zone) > 64 || region.Zone == "Local" || region.Zone == "" {
			c.AbortWithStatus(400)
			return
		}
		if _, err := time.LoadLocation(region.Zone); err != nil {
			c.AbortWithStatus(400)
			return
		}
	}
	if len(body.Suggestions) > 0 && !v.Nearby || len(body.Suggestions) > 8 {
		c.AbortWithStatus(400)
		return
	}
	for _, name := range body.Suggestions {
		if len([]rune(name)) > 80 {
			c.AbortWithStatus(400)
			return
		}
	}
	if body.Observed.Before(v.Granted) {
		c.AbortWithStatus(400)
		return
	}
	if body.Start.Before(v.Granted) {
		body.Start = v.Granted
	}
	refresh := false
	if old := v.Observation; old != nil {
		if !body.Observed.After(old.Observed) {
			c.Status(204)
			return
		}
		changedRegion := body.Region != nil && (old.Region == nil || *old.Region != *body.Region)
		if old.Start.Equal(body.Start) && old.Stage == body.Stage && !changedRegion {
			// A recheck is still about the original transition. Retain its
			// origin and reference time so relative waits do not restart.
			refresh = true
			if !v.Waiting || v.Next != nil && v.Next.After(now) {
				c.Status(204)
				return
			}
		}
	}
	// A stage that flips back and forth is usually a drifting fix, not a new
	// chapter. Every observation still lands, but a stage change inside the
	// debounce window keeps the reference time where the transition began —
	// relative waits must not be moved by jitter — and schedules the wake-up
	// at the end of the window, so a burst of flips costs one look instead of
	// one per flip. Fresh evidence for the same transition is not a flip: a
	// check that is waiting for evidence still wakes the moment it arrives.
	debounced := !refresh && v.LastAt != nil && now.Sub(*v.LastAt) < checkObservationDebounce
	if !refresh {
		v.PreviousObservation = v.Observation
		if !debounced {
			v.Reference = body.Observed
		}
	}
	v.Revision++
	v.Observation = &body.checkObservation
	due := now
	if debounced {
		due = v.LastAt.Add(checkObservationDebounce)
	}
	v.Next = &due
	v.Waiting = false
	blob, err = s.sealCheck(owner.ID, v)
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	res, err := db.ExecContext(ctx, `UPDATE harness.companion_checks SET settings_enc=$1,due=$2,revision=revision+1,lease=NULL,leased_until=NULL WHERE owner_id=$3 AND id=$4 AND revision=$5`, blob, due, owner.ID, id, body.Revision)
	if err != nil {
		dailyBriefError(c, err)
		return
	}
	if n, _ := res.RowsAffected(); n != 1 {
		c.AbortWithStatus(409)
		return
	}
	c.Status(204)
}
