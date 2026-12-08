package travel

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"sort"
	"strings"
)

type HTTP struct {
	service                *Service
	sources                *SourceReader
	calendarAgentAvailable bool
}

func NewHTTP(service *Service, sources *SourceReader) *HTTP {
	return &HTTP{service: service, sources: sources}
}

func (h *HTTP) SetCalendarAgentAvailable() {
	h.calendarAgentAvailable = true
}

func decodeRequest(w http.ResponseWriter, r *http.Request, destination any) error {
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256<<10))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(destination); err != nil {
		return ErrInvalidArguments
	}
	if err := decoder.Decode(new(any)); !errors.Is(err, io.EOF) {
		return ErrInvalidArguments
	}
	return nil
}

func travelJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

func travelError(w http.ResponseWriter, err error) {
	status, code := http.StatusServiceUnavailable, "provider_unavailable"
	switch {
	case errors.Is(err, ErrInvalidArguments):
		status, code = 400, "invalid_arguments"
	case errors.Is(err, ErrNotFound):
		status, code = 404, "not_found"
	case errors.Is(err, ErrDigestMismatch):
		status, code = 403, "digest_mismatch"
	case errors.Is(err, ErrPermissionRequired):
		status, code = 403, "permission_required"
	case errors.Is(err, ErrUnsupported):
		status, code = 409, "capability_unsupported"
	case errors.Is(err, ErrVersionConflict):
		status, code = 409, "version_conflict"
	case errors.Is(err, ErrIdempotencyConflict):
		status, code = 409, "idempotency_conflict"
	case errors.Is(err, ErrProposalExpired):
		status, code = 409, "proposal_expired"
	case errors.Is(err, ErrQuoteChanged):
		status, code = 409, "quote_changed"
	case errors.Is(err, ErrBookingIntentInUse):
		status, code = 409, "booking_intent_in_use"
	case errors.Is(err, ErrBookingNotDispatched):
		status, code = 409, "booking_not_dispatched"
	case errors.Is(err, ErrLockedField):
		status, code = 409, "locked_field"
	case errors.Is(err, ErrUncertain):
		status, code = 409, "operation_uncertain"
	}
	travelJSON(w, status, map[string]any{"error": map[string]string{"code": code, "message": "The requested travel action could not be completed."}})
}

type OwnerHandler func(http.ResponseWriter, *http.Request, string)

// RegisterOwnerRoutes publishes one route table. The host supplies the verified
// owner, path parameters, and its rate-limiting middleware.
func (h *HTTP) RegisterOwnerRoutes(register func(method, path string, handler OwnerHandler)) {
	register(http.MethodGet, "/capabilities", h.authorized(false, h.capabilities))
	register(http.MethodPost, "/tools/call", h.authorized(false, h.callTool))
	register(http.MethodPost, "/source", h.authorized(false, h.readSource))
	register(http.MethodPost, "/bookings/preview", h.authorized(true, h.previewBooking))
	register(http.MethodPost, "/bookings/confirm", h.authorized(true, h.confirmBooking))
	register(http.MethodGet, "/bookings/operations/:id", h.authorized(true, h.getBookingOperation))
	register(http.MethodPost, "/calendar/list", h.authorized(true, h.listCalendars))
	register(http.MethodPost, "/calendar/availability", h.authorized(true, h.calendarAvailability))
	register(http.MethodGet, "/calendar/availability-revision", h.authorized(true, h.calendarAvailabilityRevision))
	register(http.MethodPost, "/calendar/bindings/preview-delete", h.authorized(true, h.previewCalendarDelete))
	register(http.MethodPost, "/calendar/preview", h.authorized(true, h.previewCalendar))
	register(http.MethodPost, "/calendar/confirm", h.authorized(true, h.confirmCalendar))
	register(http.MethodGet, "/calendar/bindings", h.authorized(true, h.listBindings))
	register(http.MethodPost, "/calendar/coordination", h.authorized(true, h.createCalendarCoordination))
	register(http.MethodGet, "/calendar/coordination/:id", h.authorized(true, coordinationRoute(h.getCalendarCoordination)))
	register(http.MethodPost, "/calendar/coordination/:id/share", h.authorized(true, coordinationRoute(h.shareCalendarCoordination)))
	register(http.MethodDelete, "/calendar/coordination/:id", h.authorized(true, coordinationRoute(h.revokeCalendarCoordination)))
	register(http.MethodPost, "/calendar/coordination/:id/preview-booking", h.authorized(true, coordinationRoute(h.previewCalendarCoordinationBooking)))
	register(http.MethodPost, "/calendar/coordination/:id/confirm-booking", h.authorized(true, coordinationRoute(h.confirmCalendarCoordinationBooking)))
	register(http.MethodPost, "/operations/:id/reconcile", h.authorized(true, h.reconcileOperation))
	register(http.MethodPost, "/plans/preview-user-edit", h.authorized(true, h.previewPlan(true)))
	register(http.MethodPost, "/plans/preview", h.authorized(true, h.previewPlan(false)))
	register(http.MethodPost, "/proposals/confirm", h.authorized(true, h.confirmProposal))
	register(http.MethodGet, "/plans/:id", h.authorized(true, h.getPlan))
	register(http.MethodGet, "/plans", h.authorized(true, h.listPlans))
	register(http.MethodGet, "/proposals/:id/operation", h.authorized(true, h.getProposalOperation))
	register(http.MethodGet, "/operations", h.authorized(true, h.listOperations))
	register(http.MethodGet, "/operations/:id", h.authorized(true, h.getOperation))
}

func (h *HTTP) authorized(requiresAccountStore bool, next OwnerHandler) OwnerHandler {
	return func(w http.ResponseWriter, r *http.Request, owner string) {
		if owner == "" {
			travelJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
			return
		}
		if requiresAccountStore && h.service == nil {
			travelError(w, ErrUnavailable)
			return
		}
		next(w, r, owner)
	}
}

func (h *HTTP) capabilities(w http.ResponseWriter, r *http.Request, owner string) {
	readCalendar, writeCalendar := false, false
	if h.service != nil && h.service.calendar != nil {
		readCalendar = h.service.calendar.CheckAccess(r.Context(), owner, false) == nil
		writeCalendar = h.service.calendar.CheckAccess(r.Context(), owner, true) == nil
	}
	travelJSON(w, http.StatusOK, map[string]bool{
		"source_read":                 h.sources != nil,
		"account_plans":               h.service != nil,
		"calendar_read":               readCalendar,
		"calendar_write":              writeCalendar,
		"calendar_coordination_agent": h.calendarAgentAvailable,
		"activity_booking":            h.service != nil && h.service.booking != nil && h.service.bookingGuard != nil,
	})
}

func (h *HTTP) callTool(w http.ResponseWriter, r *http.Request, _ string) {
	var body struct {
		Name      string          `json:"name"`
		Arguments json.RawMessage `json:"arguments"`
	}
	if err := decodeRequest(w, r, &body); err != nil {
		travelError(w, err)
		return
	}
	// Confirmation/apply commands are intentionally absent from the model registry.
	if body.Name != "read_source" {
		travelJSON(w, 403, map[string]string{"error": "tool_not_allowed"})
		return
	}
	var args SourceRequest
	decoder := json.NewDecoder(strings.NewReader(string(body.Arguments)))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&args) != nil {
		travelError(w, ErrInvalidArguments)
		return
	}
	if h.sources == nil {
		travelError(w, ErrUnavailable)
		return
	}
	travelJSON(w, 200, h.sources.Read(r.Context(), args))
}

func (h *HTTP) readSource(w http.ResponseWriter, r *http.Request, _ string) {
	var body SourceRequest
	if err := decodeRequest(w, r, &body); err != nil {
		travelError(w, err)
		return
	}
	if h.sources == nil {
		travelError(w, ErrUnavailable)
		return
	}
	travelJSON(w, 200, h.sources.Read(r.Context(), body))
}

func (h *HTTP) listCalendars(w http.ResponseWriter, r *http.Request, owner string) {
	var body struct {
		CalendarRef string        `json:"calendarRef"`
		Range       CalendarRange `json:"range"`
	}
	if err := decodeRequest(w, r, &body); err != nil {
		travelError(w, err)
		return
	}
	if h.service.calendar == nil {
		travelError(w, ErrUnavailable)
		return
	}
	if err := h.service.calendar.CheckAccess(r.Context(), owner, false); err != nil {
		travelError(w, err)
		return
	}
	page, err := h.service.calendar.List(r.Context(), owner, body.CalendarRef, body.Range)
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, 200, page)
}

func (h *HTTP) calendarAvailability(w http.ResponseWriter, r *http.Request, owner string) {
	var body struct {
		Range CalendarRange `json:"range"`
	}
	if err := decodeRequest(w, r, &body); err != nil {
		travelError(w, err)
		return
	}
	provider, ok := h.service.calendar.(calendarAvailabilityProvider)
	if !ok {
		travelError(w, ErrUnavailable)
		return
	}
	availability, err := provider.Availability(r.Context(), owner, body.Range)
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, http.StatusOK, availability)
}

func (h *HTTP) calendarAvailabilityRevision(w http.ResponseWriter, r *http.Request, owner string) {
	provider, ok := h.service.calendar.(calendarAvailabilityProvider)
	if !ok {
		travelError(w, ErrUnavailable)
		return
	}
	revision, err := provider.AvailabilityRevision(r.Context(), owner)
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, http.StatusOK, map[string]string{"grantRevision": revision})
}

func (h *HTTP) previewCalendarDelete(w http.ResponseWriter, r *http.Request, owner string) {
	var body struct {
		Binding        CalendarBinding `json:"binding"`
		IdempotencyKey string          `json:"idempotencyKey"`
	}
	if err := decodeRequest(w, r, &body); err != nil {
		travelError(w, err)
		return
	}
	proposal, err := h.service.PreviewBoundCalendarDelete(r.Context(), owner, body.Binding, body.IdempotencyKey)
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, 200, proposal)
}

func (h *HTTP) previewCalendar(w http.ResponseWriter, r *http.Request, owner string) {
	var body struct {
		CalendarPreviewRequest
		IdempotencyKey string `json:"idempotencyKey"`
	}
	if err := decodeRequest(w, r, &body); err != nil {
		travelError(w, err)
		return
	}
	proposal, err := h.service.PreviewCalendar(r.Context(), owner, body.CalendarPreviewRequest, body.IdempotencyKey)
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, 200, proposal)
}

func (h *HTTP) confirmCalendar(w http.ResponseWriter, r *http.Request, owner string) {
	var body ConfirmRequest
	if err := decodeRequest(w, r, &body); err != nil {
		travelError(w, err)
		return
	}
	op, err := h.service.ConfirmCalendar(r.Context(), owner, body)
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, 200, op)
}

func (h *HTTP) listBindings(w http.ResponseWriter, r *http.Request, owner string) {
	state, err := h.service.store.Read(r.Context(), owner)
	if err != nil {
		travelError(w, err)
		return
	}
	bindings := []CalendarBinding{}
	for _, binding := range state.Bindings {
		bindings = append(bindings, binding)
	}
	travelJSON(w, 200, map[string]any{"bindings": bindings})
}

func (h *HTTP) reconcileOperation(w http.ResponseWriter, r *http.Request, owner string) {
	id := r.PathValue("id")
	op, err := h.service.Reconcile(r.Context(), owner, id)
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, 200, op)
}

func (h *HTTP) previewPlan(userEdit bool) OwnerHandler {
	return func(w http.ResponseWriter, r *http.Request, owner string) {
		var body struct {
			PlanPreviewRequest
			IdempotencyKey string `json:"idempotencyKey"`
		}
		if err := decodeRequest(w, r, &body); err != nil {
			travelError(w, err)
			return
		}
		var proposal Proposal
		var err error
		if userEdit {
			proposal, err = h.service.PreviewUserPlan(r.Context(), owner, body.PlanPreviewRequest, body.IdempotencyKey)
		} else {
			proposal, err = h.service.PreviewPlan(r.Context(), owner, body.PlanPreviewRequest, body.IdempotencyKey)
		}
		if err != nil {
			travelError(w, err)
			return
		}
		travelJSON(w, 200, proposal)
	}
}

func (h *HTTP) confirmProposal(w http.ResponseWriter, r *http.Request, owner string) {
	var body ConfirmRequest
	if err := decodeRequest(w, r, &body); err != nil {
		travelError(w, err)
		return
	}
	operation, err := h.service.Confirm(r.Context(), owner, body)
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, 200, operation)
}

func (h *HTTP) getPlan(w http.ResponseWriter, r *http.Request, owner string) {
	plan, err := h.service.GetPlan(r.Context(), owner, r.PathValue("id"))
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, 200, plan)
}

func (h *HTTP) listPlans(w http.ResponseWriter, r *http.Request, owner string) {
	state, err := h.service.store.Read(r.Context(), owner)
	if err != nil {
		travelError(w, err)
		return
	}
	plans := []Plan{}
	for _, plan := range state.Plans {
		plans = append(plans, plan)
	}
	sort.Slice(plans, func(i, j int) bool {
		if plans[i].UpdatedAt == plans[j].UpdatedAt {
			return plans[i].ID < plans[j].ID
		}
		return plans[i].UpdatedAt > plans[j].UpdatedAt
	})
	travelJSON(w, 200, map[string]any{"plans": plans})
}

func (h *HTTP) getProposalOperation(w http.ResponseWriter, r *http.Request, owner string) {
	id := r.PathValue("id")
	operation, err := h.service.GetProposalOperation(r.Context(), owner, id)
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, 200, operation)
}

func (h *HTTP) listOperations(w http.ResponseWriter, r *http.Request, owner string) {
	state, err := h.service.store.Read(r.Context(), owner)
	if err != nil {
		travelError(w, err)
		return
	}
	operations := []map[string]string{}
	for _, op := range state.Operations {
		if op.State == "uncertain" || op.State == "executing" || op.State == "partial" {
			operations = append(operations, map[string]string{"id": op.ID, "proposalId": op.ProposalID, "state": op.State, "readbackStatus": op.ReadbackStatus})
		}
	}
	sort.Slice(operations, func(i, j int) bool { return operations[i]["id"] < operations[j]["id"] })
	hasMore := len(operations) > 100
	if hasMore {
		operations = operations[:100]
	}
	travelJSON(w, 200, map[string]any{"operations": operations, "hasMore": hasMore})
}

func (h *HTTP) getOperation(w http.ResponseWriter, r *http.Request, owner string) {
	op, err := h.service.GetOperation(r.Context(), owner, r.PathValue("id"))
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, 200, op)
}

// ServePublicSource reads only caller-supplied public content. It has no account
// repository access; its host route must enforce per-IP and global read limits.
func (h *HTTP) ServePublicSource(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	var body SourceRequest
	if err := decodeRequest(w, r, &body); err != nil {
		travelError(w, err)
		return
	}
	if h.sources == nil {
		travelError(w, ErrUnavailable)
		return
	}
	travelJSON(w, http.StatusOK, h.sources.Read(r.Context(), body))
}
