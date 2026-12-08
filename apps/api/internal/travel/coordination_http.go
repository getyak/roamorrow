package travel

import (
	"net/http"
	"strings"
)

func coordinationRoute(next func(http.ResponseWriter, *http.Request, string, string)) OwnerHandler {
	return func(w http.ResponseWriter, r *http.Request, owner string) {
		id := r.PathValue("id")
		if !strings.HasPrefix(id, "calcoord_") || len(id) != len("calcoord_")+32 {
			travelError(w, ErrNotFound)
			return
		}
		next(w, r, owner, id)
	}
}

func writeCoordinationResult(w http.ResponseWriter, result CoordinationStatus, err error) {
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, http.StatusOK, result)
}

func (h *HTTP) createCalendarCoordination(w http.ResponseWriter, r *http.Request, owner string) {
	var request CoordinationRequest
	if err := decodeRequest(w, r, &request); err != nil {
		travelError(w, err)
		return
	}
	status, err := h.service.CreateCoordination(r.Context(), owner, request)
	writeCoordinationResult(w, status, err)
}

func (h *HTTP) getCalendarCoordination(w http.ResponseWriter, r *http.Request, owner, id string) {
	status, err := h.service.GetCoordination(r.Context(), owner, id)
	writeCoordinationResult(w, status, err)
}

func (h *HTTP) revokeCalendarCoordination(w http.ResponseWriter, r *http.Request, owner, id string) {
	status, err := h.service.RevokeCoordination(r.Context(), owner, id)
	writeCoordinationResult(w, status, err)
}

func (h *HTTP) shareCalendarCoordination(w http.ResponseWriter, r *http.Request, owner, id string) {
	var request struct {
		ShareBusy bool `json:"shareBusy"`
	}
	if decodeRequest(w, r, &request) != nil || !request.ShareBusy {
		travelError(w, ErrInvalidArguments)
		return
	}
	status, err := h.service.ShareCoordination(r.Context(), owner, id)
	writeCoordinationResult(w, status, err)
}

func (h *HTTP) previewCalendarCoordinationBooking(w http.ResponseWriter, r *http.Request, owner, id string) {
	var request struct{}
	if err := decodeRequest(w, r, &request); err != nil {
		travelError(w, err)
		return
	}
	proposal, err := h.service.PreviewCoordinationBooking(r.Context(), owner, id)
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, http.StatusOK, proposal)
}

func (h *HTTP) confirmCalendarCoordinationBooking(w http.ResponseWriter, r *http.Request, owner, id string) {
	var request ConfirmRequest
	if err := decodeRequest(w, r, &request); err != nil {
		travelError(w, err)
		return
	}
	operation, err := h.service.ConfirmCoordinationBooking(r.Context(), owner, id, request)
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, http.StatusOK, operation)
}
