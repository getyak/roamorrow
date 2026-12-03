package travel

import (
	"context"
	"errors"
	"strings"
	"time"
)

var ErrQuoteChanged = errors.New("booking quote changed")

type BookingRequest struct {
	ActivityID string    `json:"activityId"`
	StartsAt   time.Time `json:"startsAt"`
	Guests     int       `json:"guests"`
}

type BookingQuote struct {
	ID           string         `json:"id"`
	Version      string         `json:"version"`
	Request      BookingRequest `json:"request"`
	Title        string         `json:"title"`
	AmountMinor  int64          `json:"amountMinor"`
	Currency     string         `json:"currency"`
	Cancellation string         `json:"cancellation"`
	ExpiresAt    time.Time      `json:"expiresAt"`
}

type BookingProposal struct {
	ID          string       `json:"id"`
	Digest      string       `json:"digest"`
	Quote       BookingQuote `json:"quote"`
	CreatedAt   time.Time    `json:"createdAt"`
	OperationID string       `json:"operationId,omitempty"`
	Invalidated bool         `json:"invalidated,omitempty"`
}

type BookingReceipt struct {
	QuoteID      string `json:"quoteId"`
	QuoteVersion string `json:"quoteVersion"`
	OrderID      string `json:"orderId"`
	PaymentID    string `json:"paymentId"`
	Currency     string `json:"currency"`
	AmountMinor  int64  `json:"amountMinor"`
}

type BookingOperation struct {
	ID         string          `json:"id"`
	ProposalID string          `json:"proposalId"`
	State      string          `json:"state"`
	Receipt    *BookingReceipt `json:"receipt,omitempty"`
	ApprovedAt time.Time       `json:"approvedAt"`
	VerifiedAt *time.Time      `json:"verifiedAt,omitempty"`
}

type BookingProvider interface {
	Quote(ctx context.Context, owner string, request BookingRequest) (BookingQuote, error)
	// Book must match the approved quote atomically and deduplicate the operation ID.
	Book(ctx context.Context, owner string, approved BookingQuote, operationID string) (BookingReceipt, error)
	ReadBooking(ctx context.Context, owner string, operationID string) (BookingReceipt, error)
}

func (s *Service) SetBookingProvider(provider BookingProvider) { s.booking = provider }

func (s *Service) bookingQuote(ctx context.Context, owner string, request BookingRequest) (BookingQuote, error) {
	quote, err := s.booking.Quote(ctx, owner, request)
	if err != nil {
		return BookingQuote{}, err
	}
	quote.Request.StartsAt = quote.Request.StartsAt.UTC()
	quote.ExpiresAt = quote.ExpiresAt.UTC()
	currency := quote.Currency
	if quote.Request != request || !validKey(quote.ID) || !validKey(quote.Version) ||
		strings.TrimSpace(quote.Title) == "" || len(quote.Title) > 240 ||
		strings.TrimSpace(quote.Cancellation) == "" || len(quote.Cancellation) > 4000 ||
		quote.AmountMinor <= 0 || len(currency) != 3 || strings.Trim(currency, "ABCDEFGHIJKLMNOPQRSTUVWXYZ") != "" ||
		!s.now().Before(quote.ExpiresAt) || !quote.ExpiresAt.Before(request.StartsAt) {
		return BookingQuote{}, ErrUnavailable
	}
	return quote, nil
}

func (s *Service) PreviewBooking(ctx context.Context, owner string, request BookingRequest, key string) (BookingProposal, error) {
	if owner == "" || s.store == nil || s.booking == nil {
		return BookingProposal{}, ErrUnavailable
	}
	request.StartsAt = request.StartsAt.UTC()
	if !validKey(key) || !validKey(request.ActivityID) || !s.now().Before(request.StartsAt) || request.Guests < 1 || request.Guests > 20 {
		return BookingProposal{}, ErrInvalidArguments
	}
	key = "booking_preview:" + key
	hash := canonicalHash(request)
	lookup := func(state AccountState) (BookingProposal, error) {
		if previous, exists := state.Keys[key]; exists {
			if hash != previous.Hash {
				return BookingProposal{}, ErrIdempotencyConflict
			}
			return state.BookingProposals[previous.Ref], nil
		}
		return BookingProposal{}, nil
	}
	state, err := s.store.Read(ctx, owner)
	if err != nil {
		return BookingProposal{}, err
	}
	if previous, err := lookup(state); err != nil || previous.ID != "" {
		return previous, err
	}
	quote, err := s.bookingQuote(ctx, owner, request)
	if err != nil {
		return BookingProposal{}, err
	}
	result := BookingProposal{ID: newID("booking_"), Quote: quote, CreatedAt: s.now().UTC()}
	result.Digest = canonicalHash(result)
	err = s.store.Update(ctx, owner, func(state *AccountState) error {
		state.initialize()
		if previous, err := lookup(*state); err != nil || previous.ID != "" {
			result = previous
			return err
		}
		state.BookingProposals[result.ID] = result
		state.Keys[key] = IdempotencyRecord{Hash: hash, Ref: result.ID}
		return nil
	})
	return result, err
}

func (s *Service) ConfirmBooking(ctx context.Context, owner string, request ConfirmRequest) (BookingOperation, error) {
	if owner == "" || s.store == nil || s.booking == nil {
		return BookingOperation{}, ErrUnavailable
	}
	if !validKey(request.IdempotencyKey) || !validKey(request.ProposalID) || !validKey(request.Digest) {
		return BookingOperation{}, ErrInvalidArguments
	}
	key, hash := "booking_confirm:"+request.IdempotencyKey, canonicalHash(request)
	lookup := func(state AccountState) (BookingProposal, BookingOperation, error) {
		if previous, exists := state.Keys[key]; exists && previous.Hash != hash {
			return BookingProposal{}, BookingOperation{}, ErrIdempotencyConflict
		}
		proposal, exists := state.BookingProposals[request.ProposalID]
		switch {
		case !exists:
			return proposal, BookingOperation{}, ErrNotFound
		case proposal.Digest != request.Digest:
			return proposal, BookingOperation{}, ErrDigestMismatch
		case proposal.OperationID != "":
			return proposal, state.BookingOperations[proposal.OperationID], nil
		case proposal.Invalidated:
			return proposal, BookingOperation{}, ErrQuoteChanged
		case !s.now().Before(proposal.Quote.ExpiresAt):
			return proposal, BookingOperation{}, ErrProposalExpired
		default:
			return proposal, BookingOperation{}, nil
		}
	}
	state, err := s.store.Read(ctx, owner)
	if err != nil {
		return BookingOperation{}, err
	}
	proposal, operation, err := lookup(state)
	if err != nil {
		return operation, err
	}
	var currentQuote BookingQuote
	if operation.ID == "" {
		currentQuote, err = s.bookingQuote(ctx, owner, proposal.Quote.Request)
		if err != nil {
			return BookingOperation{}, err
		}
	}
	var admitted, changed bool
	err = s.store.Update(ctx, owner, func(state *AccountState) error {
		current, existing, err := lookup(*state)
		if err != nil {
			return err
		}
		if existing.ID != "" {
			operation = existing
			state.Keys[key] = IdempotencyRecord{Hash: hash, Ref: existing.ID}
			return nil
		}
		if currentQuote != current.Quote {
			current.Invalidated = true
			state.BookingProposals[current.ID] = current
			changed = true
			return nil
		}
		operation = BookingOperation{ID: newID("bookop_"), ProposalID: current.ID, State: "executing", ApprovedAt: s.now().UTC()}
		current.OperationID = operation.ID
		state.BookingProposals[current.ID], state.BookingOperations[operation.ID] = current, operation
		state.Keys[key] = IdempotencyRecord{Hash: hash, Ref: operation.ID}
		admitted = true
		return nil
	})
	if err != nil || !admitted {
		if changed {
			return operation, ErrQuoteChanged
		}
		if err != nil {
			return BookingOperation{}, err
		}
		return bookingResult(operation)
	}

	bookCtx, stopBook := context.WithTimeout(ctx, min(10*time.Second, proposal.Quote.ExpiresAt.Sub(s.now())))
	bookErr := bookCtx.Err()
	if bookErr == nil {
		_, bookErr = s.booking.Book(bookCtx, owner, proposal.Quote, operation.ID)
	}
	stopBook()
	// Complete the ledger even when the client left after initiating the side effect.
	settleCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	if errors.Is(bookErr, ErrQuoteChanged) {
		operation.State = "quote_changed"
	} else {
		operation.State = "unknown"
		if receipt, err := s.booking.ReadBooking(settleCtx, owner, operation.ID); err == nil && receiptMatchesQuote(receipt, proposal.Quote) {
			observedAt := s.now().UTC()
			operation.State, operation.Receipt, operation.VerifiedAt = "succeeded", &receipt, &observedAt
		}
	}
	if err := s.store.Update(settleCtx, owner, func(state *AccountState) error {
		current, exists := state.BookingOperations[operation.ID]
		if !exists {
			return ErrNotFound
		}
		if current.State == "succeeded" {
			operation = current
		} else {
			state.BookingOperations[operation.ID] = operation
		}
		return nil
	}); err != nil {
		// A persisted execution claim still prevents another dispatch.
		return BookingOperation{ID: operation.ID, ProposalID: proposal.ID, State: "unknown", ApprovedAt: operation.ApprovedAt}, ErrUncertain
	}
	return bookingResult(operation)
}

func bookingResult(operation BookingOperation) (BookingOperation, error) {
	switch operation.State {
	case "quote_changed":
		return operation, ErrQuoteChanged
	case "unknown":
		return operation, ErrUncertain
	default:
		return operation, nil
	}
}

func (s *Service) GetBookingOperation(ctx context.Context, owner, operationID string) (BookingOperation, error) {
	if owner == "" || s.store == nil || s.booking == nil {
		return BookingOperation{}, ErrUnavailable
	}
	if !validKey(operationID) {
		return BookingOperation{}, ErrInvalidArguments
	}
	state, err := s.store.Read(ctx, owner)
	if err != nil {
		return BookingOperation{}, err
	}
	operation, exists := state.BookingOperations[operationID]
	if !exists {
		return BookingOperation{}, ErrNotFound
	}
	if operation.State != "executing" && operation.State != "unknown" {
		return operation, nil
	}
	proposal, exists := state.BookingProposals[operation.ProposalID]
	if !exists {
		return BookingOperation{}, ErrNotFound
	}
	receipt, err := s.booking.ReadBooking(ctx, owner, operation.ID)
	if err != nil || !receiptMatchesQuote(receipt, proposal.Quote) {
		return operation, nil
	}
	err = s.store.Update(ctx, owner, func(state *AccountState) error {
		var exists bool
		operation, exists = state.BookingOperations[operationID]
		if !exists {
			return ErrNotFound
		}
		if operation.State == "executing" || operation.State == "unknown" {
			observedAt := s.now().UTC()
			operation.State, operation.Receipt, operation.VerifiedAt = "succeeded", &receipt, &observedAt
			state.BookingOperations[operation.ID] = operation
		}
		return nil
	})
	return operation, err
}

func receiptMatchesQuote(receipt BookingReceipt, quote BookingQuote) bool {
	return receipt.QuoteID == quote.ID && receipt.QuoteVersion == quote.Version &&
		receipt.Currency == quote.Currency && receipt.AmountMinor == quote.AmountMinor &&
		validKey(receipt.OrderID) && validKey(receipt.PaymentID)
}
