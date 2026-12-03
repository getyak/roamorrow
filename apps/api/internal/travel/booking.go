package travel

import (
	"context"
	"errors"
	"strings"
	"time"
)

var (
	ErrQuoteChanged         = errors.New("booking quote changed")
	ErrBookingIntentInUse   = errors.New("booking intent already has a purchase operation")
	ErrBookingNotDispatched = errors.New("booking was stopped before provider dispatch")
)

type BookingRequest struct {
	IntentID   string    `json:"intentId"`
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
	OperationID  string `json:"operationId"`
	QuoteID      string `json:"quoteId"`
	QuoteVersion string `json:"quoteVersion"`
	OrderID      string `json:"orderId"`
	PaymentID    string `json:"paymentId"`
	OrderState   string `json:"orderState"`
	PaymentState string `json:"paymentState"`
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

// BookingOwnerGuard serializes admission and dispatch with owner invalidation.
type BookingOwnerGuard func(ctx context.Context, owner string, action func() error) error

func (s *Service) SetBookingProvider(provider BookingProvider, guard BookingOwnerGuard) {
	s.booking, s.bookingGuard = provider, guard
}

func (s *Service) canBook(ctx context.Context, owner string) error {
	if owner == "" || s.store == nil || s.booking == nil || s.bookingGuard == nil {
		return ErrUnavailable
	}
	return s.bookingGuard(ctx, owner, func() error { return nil })
}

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
	if err := s.canBook(ctx, owner); err != nil {
		return BookingProposal{}, err
	}
	request.StartsAt = request.StartsAt.UTC()
	if !validKey(key) || !validKey(request.IntentID) || !validKey(request.ActivityID) || !s.now().Before(request.StartsAt) || request.Guests < 1 || request.Guests > 20 {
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
		if operation, active := blockingBookingOperation(state, request, "", ""); active {
			proposal, exists := state.BookingProposals[operation.ProposalID]
			if !exists || proposal.Quote.Request != request {
				return BookingProposal{}, ErrBookingIntentInUse
			}
			return proposal, nil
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
		if _, active := blockingBookingOperation(*state, request, quote.ID, quote.Version); active {
			return ErrBookingIntentInUse
		}
		state.BookingProposals[result.ID] = result
		state.Keys[key] = IdempotencyRecord{Hash: hash, Ref: result.ID}
		return nil
	})
	return result, err
}

func (s *Service) ConfirmBooking(ctx context.Context, owner string, request ConfirmRequest) (BookingOperation, error) {
	if err := s.canBook(ctx, owner); err != nil {
		return BookingOperation{}, err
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
			if _, active := blockingBookingOperation(state, proposal.Quote.Request, proposal.Quote.ID, proposal.Quote.Version); active {
				return proposal, BookingOperation{}, ErrBookingIntentInUse
			}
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
			updated, readErr := s.store.Read(ctx, owner)
			if readErr != nil {
				return BookingOperation{}, err
			}
			_, observed, lookupErr := lookup(updated)
			if lookupErr != nil {
				return BookingOperation{}, lookupErr
			}
			if observed.ID != "" {
				return s.bookingResult(observed)
			}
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
		return s.bookingResult(operation)
	}

	bookCtx, stopBook := context.WithTimeout(ctx, min(10*time.Second, proposal.Quote.ExpiresAt.Sub(s.now())))
	var dispatched bool
	bookErr := s.bookingGuard(bookCtx, owner, func() error {
		if err := bookCtx.Err(); err != nil {
			return err
		}
		dispatched = true
		_, err := s.booking.Book(bookCtx, owner, proposal.Quote, operation.ID)
		return err
	})
	stopBook()
	// Complete the ledger even when the client left after initiating the side effect.
	settleCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	if !dispatched {
		operation.State = "not_dispatched"
	} else if errors.Is(bookErr, ErrQuoteChanged) {
		operation.State = "quote_changed"
	} else {
		operation.State = "unknown"
		if s.canBook(settleCtx, owner) == nil {
			if receipt, err := s.booking.ReadBooking(settleCtx, owner, operation.ID); err == nil && receiptMatchesQuote(receipt, proposal.Quote, operation.ID) {
				observedAt := s.now().UTC()
				operation.State, operation.Receipt, operation.VerifiedAt = "succeeded", &receipt, &observedAt
			}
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
	if operation.Receipt != nil {
		if err := s.canBook(settleCtx, owner); err != nil {
			return BookingOperation{}, err
		}
	}
	return s.bookingResult(operation)
}

func (s *Service) bookingStatus(operation BookingOperation) BookingOperation {
	if operation.State == "executing" && !s.now().Before(operation.ApprovedAt.Add(15*time.Second)) {
		operation.State = "unknown"
	}
	return operation
}

func (s *Service) bookingResult(operation BookingOperation) (BookingOperation, error) {
	operation = s.bookingStatus(operation)
	switch operation.State {
	case "quote_changed":
		return operation, ErrQuoteChanged
	case "unknown":
		return operation, ErrUncertain
	case "not_dispatched":
		return operation, ErrBookingNotDispatched
	default:
		return operation, nil
	}
}

func (s *Service) GetBookingOperation(ctx context.Context, owner, operationID string) (BookingOperation, error) {
	if err := s.canBook(ctx, owner); err != nil {
		return BookingOperation{}, err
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
	lookupCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	receipt, err := s.booking.ReadBooking(lookupCtx, owner, operation.ID)
	if accessErr := s.canBook(ctx, owner); accessErr != nil {
		return BookingOperation{}, accessErr
	}
	if err != nil || !receiptMatchesQuote(receipt, proposal.Quote, operation.ID) {
		return s.bookingStatus(operation), nil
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

func blockingBookingOperation(state AccountState, request BookingRequest, quoteID, quoteVersion string) (BookingOperation, bool) {
	var conflict BookingOperation
	for _, operation := range state.BookingOperations {
		if operation.State == "quote_changed" || operation.State == "not_dispatched" {
			continue
		}
		quote := state.BookingProposals[operation.ProposalID].Quote
		previous := quote.Request
		sameQuote := quoteID != "" && quote.ID == quoteID && quote.Version == quoteVersion
		sameTarget := previous.ActivityID == request.ActivityID && previous.StartsAt.Equal(request.StartsAt) && previous.Guests == request.Guests
		if previous.IntentID == request.IntentID {
			return operation, true
		}
		if sameQuote || (operation.State != "succeeded" && sameTarget) {
			conflict = operation
		}
	}
	return conflict, conflict.ID != ""
}

func receiptMatchesQuote(receipt BookingReceipt, quote BookingQuote, operationID string) bool {
	return receipt.OperationID == operationID && receipt.QuoteID == quote.ID && receipt.QuoteVersion == quote.Version &&
		receipt.Currency == quote.Currency && receipt.AmountMinor == quote.AmountMinor &&
		receipt.OrderState == "confirmed" && receipt.PaymentState == "settled" &&
		validKey(receipt.OrderID) && validKey(receipt.PaymentID)
}
