package travel

import (
	"errors"
	"net/http"
	"strings"
)

func (h *HTTP) serveBooking(w http.ResponseWriter, r *http.Request, owner, path string) {
	switch {
	case r.Method == http.MethodPost && path == "/bookings/preview":
		var body struct {
			BookingRequest
			IdempotencyKey string `json:"idempotencyKey"`
		}
		if err := decodeRequest(w, r, &body); err != nil {
			travelError(w, err)
			return
		}
		proposal, err := h.service.PreviewBooking(r.Context(), owner, body.BookingRequest, body.IdempotencyKey)
		if err != nil {
			travelError(w, err)
			return
		}
		travelJSON(w, http.StatusOK, proposal)
	case r.Method == http.MethodPost && path == "/bookings/confirm":
		var body ConfirmRequest
		if err := decodeRequest(w, r, &body); err != nil {
			travelError(w, err)
			return
		}
		operation, err := h.service.ConfirmBooking(r.Context(), owner, body)
		if errors.Is(err, ErrUncertain) && operation.ID != "" || err == nil && operation.State == "executing" {
			travelJSON(w, http.StatusAccepted, operation)
			return
		}
		if err != nil {
			travelError(w, err)
			return
		}
		travelJSON(w, http.StatusOK, operation)
	case r.Method == http.MethodGet && strings.HasPrefix(path, "/bookings/operations/"):
		operation, err := h.service.GetBookingOperation(r.Context(), owner, strings.TrimPrefix(path, "/bookings/operations/"))
		if err != nil {
			travelError(w, err)
			return
		}
		travelJSON(w, http.StatusOK, operation)
	default:
		travelError(w, ErrNotFound)
	}
}
