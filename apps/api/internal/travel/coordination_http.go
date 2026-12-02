package travel

import (
	"net/http"
	"strings"
)

func (h *HTTP) serveCalendarCoordination(w http.ResponseWriter, r *http.Request, owner, path string) {
	var result CoordinationStatus
	var err error
	ctx := r.Context()
	if path == "/calendar/coordination" && r.Method == http.MethodPost {
		var request CoordinationRequest
		if decodeRequest(w, r, &request) != nil {
			travelError(w, ErrInvalidArguments)
			return
		}
		result, err = h.service.CreateCoordination(ctx, owner, request)
	} else {
		id, action, _ := strings.Cut(strings.TrimPrefix(path, "/calendar/coordination/"), "/")
		if !strings.HasPrefix(id, "calcoord_") || len(id) != len("calcoord_")+32 {
			travelError(w, ErrNotFound)
			return
		}
		switch {
		case r.Method == http.MethodGet && action == "":
			result, err = h.service.GetCoordination(ctx, owner, id)
		case r.Method == http.MethodDelete && action == "":
			result, err = h.service.RevokeCoordination(ctx, owner, id)
		case r.Method == http.MethodPost && action == "share":
			var request struct {
				ShareBusy bool `json:"shareBusy"`
			}
			if decodeRequest(w, r, &request) != nil || !request.ShareBusy {
				travelError(w, ErrInvalidArguments)
				return
			}
			result, err = h.service.ShareCoordination(ctx, owner, id)
		case r.Method == http.MethodPost && action == "preview-booking":
			var request struct{}
			if decodeRequest(w, r, &request) != nil {
				travelError(w, ErrInvalidArguments)
				return
			}
			proposal, err := h.service.PreviewCoordinationBooking(ctx, owner, id)
			if err != nil {
				travelError(w, err)
				return
			}
			travelJSON(w, http.StatusOK, proposal)
			return
		case r.Method == http.MethodPost && action == "confirm-booking":
			var request ConfirmRequest
			if decodeRequest(w, r, &request) != nil {
				travelError(w, ErrInvalidArguments)
				return
			}
			operation, err := h.service.ConfirmCoordinationBooking(ctx, owner, id, request)
			if err != nil {
				travelError(w, err)
				return
			}
			travelJSON(w, http.StatusOK, operation)
			return
		default:
			err = ErrNotFound
		}
	}
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, http.StatusOK, result)
}
