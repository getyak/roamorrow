package travel

import (
	"errors"
	"net/http"
)

func (h *HTTP) previewBooking(w http.ResponseWriter, r *http.Request, owner string) {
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
}

func (h *HTTP) confirmBooking(w http.ResponseWriter, r *http.Request, owner string) {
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
}

func (h *HTTP) getBookingOperation(w http.ResponseWriter, r *http.Request, owner string) {
	operation, err := h.service.GetBookingOperation(r.Context(), owner, r.PathValue("id"))
	if err != nil {
		travelError(w, err)
		return
	}
	travelJSON(w, http.StatusOK, operation)
}
