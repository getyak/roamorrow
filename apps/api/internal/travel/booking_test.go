package travel

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

type testBookingProvider struct {
	quote       BookingQuote
	nextQuote   *BookingQuote
	onQuote     func()
	bookings    map[string]BookingReceipt
	submissions int
	loseReply   bool
	hideReceipt bool
}

func allowTestBooking(_ context.Context, _ string, action func() error) error { return action() }

func (p *testBookingProvider) Quote(_ context.Context, _ string, request BookingRequest) (BookingQuote, error) {
	if p.onQuote != nil {
		p.onQuote()
	}
	quote := p.quote
	quote.Request.IntentID = request.IntentID
	return quote, nil
}

func (p *testBookingProvider) Book(_ context.Context, owner string, approved BookingQuote, operationID string) (BookingReceipt, error) {
	p.submissions++
	if owner != "owner" {
		return BookingReceipt{}, ErrPermissionRequired
	}
	if p.nextQuote != nil {
		p.quote, p.nextQuote = *p.nextQuote, nil
	}
	current := p.quote
	current.Request.IntentID = approved.Request.IntentID
	if approved != current {
		return BookingReceipt{}, ErrQuoteChanged
	}
	if previous, exists := p.bookings[operationID]; exists {
		return previous, nil
	}
	receipt := BookingReceipt{
		OperationID: operationID, QuoteID: approved.ID, QuoteVersion: approved.Version, OrderID: "order_" + operationID,
		PaymentID: "payment_" + operationID, OrderState: "confirmed", PaymentState: "settled",
		Currency: approved.Currency, AmountMinor: approved.AmountMinor,
	}
	p.bookings[operationID] = receipt
	if p.loseReply {
		return BookingReceipt{}, context.DeadlineExceeded
	}
	return receipt, nil
}

func TestBookingRejectsPriceDriftAtProviderAdmission(t *testing.T) {
	ctx := context.Background()
	s, _ := testService()
	request := BookingRequest{IntentID: "fixture-intent", ActivityID: "fixture-museum", StartsAt: s.now().Add(48 * time.Hour), Guests: 2}
	quote := BookingQuote{ID: "museum-quote", Version: "v1", Request: request, Title: "Workshop",
		AmountMinor: 5000, Currency: "CNY", Cancellation: "Refund until the prior day", ExpiresAt: s.now().Add(time.Minute)}
	revised := quote
	revised.Version, revised.AmountMinor = "v2", 7000
	provider := &testBookingProvider{quote: quote, nextQuote: &revised, bookings: map[string]BookingReceipt{}}
	s.SetBookingProvider(provider, allowTestBooking)
	preview, err := s.PreviewBooking(ctx, "owner", request, "preview")
	if err != nil {
		t.Fatal(err)
	}
	approval := ConfirmRequest{ProposalID: preview.ID, Digest: preview.Digest, IdempotencyKey: "approval"}
	operation, err := s.ConfirmBooking(ctx, "owner", approval)
	if !errors.Is(err, ErrQuoteChanged) || operation.State != "quote_changed" || len(provider.bookings) != 0 {
		t.Fatalf("provider accepted stale terms: %+v, %v", operation, err)
	}
	approval.IdempotencyKey = "replay"
	replay, err := s.ConfirmBooking(ctx, "owner", approval)
	if !errors.Is(err, ErrQuoteChanged) || replay.ID != operation.ID || provider.submissions != 1 || len(provider.bookings) != 0 {
		t.Fatalf("stale confirmation was re-dispatched: %+v, %v", replay, err)
	}
}

func (p *testBookingProvider) ReadBooking(_ context.Context, owner, operationID string) (BookingReceipt, error) {
	if owner != "owner" {
		return BookingReceipt{}, ErrPermissionRequired
	}
	result, ok := p.bookings[operationID]
	if !ok || p.hideReceipt {
		return BookingReceipt{}, ErrNotFound
	}
	return result, nil
}

func TestBookingHTTPDoesNotExposeConfirmationToModelsAndRecoversAReceipt(t *testing.T) {
	s, _ := testService()
	input := BookingRequest{IntentID: "fixture-intent", ActivityID: "fixture-workshop", StartsAt: s.now().Add(48 * time.Hour), Guests: 2}
	provider := &testBookingProvider{quote: BookingQuote{
		ID: "fixture-quote", Version: "r1", Request: input, Title: "Workshop", Currency: "CNY", AmountMinor: 8500,
		Cancellation: "Refund before the start date", ExpiresAt: s.now().Add(time.Minute),
	}, bookings: map[string]BookingReceipt{}, loseReply: true, hideReceipt: true}
	s.SetBookingProvider(provider, allowTestBooking)
	handler := NewHTTP(s, nil)
	call := func(method, path, owner string, body any) *httptest.ResponseRecorder {
		t.Helper()
		content, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		response := httptest.NewRecorder()
		serveOwner(handler, response, httptest.NewRequest(method, "/v1/travel"+path, bytes.NewReader(content)), owner)
		return response
	}
	response := call(http.MethodPost, "/bookings/preview", "owner", struct {
		BookingRequest
		IdempotencyKey string `json:"idempotencyKey"`
	}{input, "preview"})
	var proposal BookingProposal
	if response.Code != http.StatusOK || json.Unmarshal(response.Body.Bytes(), &proposal) != nil || proposal.ID == "" {
		t.Fatalf("could not read preview: %d", response.Code)
	}
	request := ConfirmRequest{ProposalID: proposal.ID, Digest: proposal.Digest, IdempotencyKey: "confirm"}
	if result := call(http.MethodPost, "/tools/call", "owner", map[string]any{"name": "confirm_booking", "arguments": request}); result.Code != http.StatusForbidden {
		t.Fatalf("model-facing route accepted a charge: %d", result.Code)
	}
	if result := call(http.MethodPost, "/bookings/confirm", "", request); result.Code != http.StatusUnauthorized || provider.submissions != 0 {
		t.Fatal("unauthenticated request initiated a charge")
	}
	response = call(http.MethodPost, "/bookings/confirm", "owner", request)
	var operation BookingOperation
	if response.Code != http.StatusAccepted || json.Unmarshal(response.Body.Bytes(), &operation) != nil || operation.State != "unknown" {
		t.Fatalf("missing receipt must be distinguishable from a completed booking: %d", response.Code)
	}
	provider.hideReceipt = false
	path := "/bookings/operations/" + operation.ID
	if result := call(http.MethodGet, path, "other", nil); result.Code != http.StatusNotFound {
		t.Fatal("another owner could read this booking operation")
	}
	response = call(http.MethodGet, path, "owner", nil)
	if response.Code != http.StatusOK || !strings.Contains(response.Body.String(), `"state":"succeeded"`) || provider.submissions != 1 {
		t.Fatalf("receipt recovery must avoid sending another charge: %d", response.Code)
	}
}

func TestBookingCase19BindsApprovalToFinalPriceAndReceipts(t *testing.T) {
	ctx := context.Background()
	s, _ := testService()
	request := BookingRequest{IntentID: "fixture-intent", ActivityID: "fixture-museum", StartsAt: s.now().Add(48 * time.Hour), Guests: 2}
	provider := &testBookingProvider{quote: BookingQuote{
		ID: "museum-weekend", Version: "v1", Request: request, Title: "Museum workshop",
		AmountMinor: 5200, Currency: "CNY", Cancellation: "Full refund until the prior day",
		ExpiresAt: s.now().Add(5 * time.Minute),
	}, bookings: map[string]BookingReceipt{}, loseReply: true}
	s.SetBookingProvider(provider, allowTestBooking)

	first, err := s.PreviewBooking(ctx, "owner", request, "first_quote")
	if err != nil || first.Quote != provider.quote || first.Digest == "" || provider.submissions != 0 {
		t.Fatalf("preview did not represent the provider quote without side effects: %+v, %v", first, err)
	}
	oldApproval := ConfirmRequest{ProposalID: first.ID, Digest: first.Digest, IdempotencyKey: "first_approval"}
	provider.quote.Version, provider.quote.AmountMinor = "v2", 6000
	if _, err := s.ConfirmBooking(ctx, "owner", oldApproval); !errors.Is(err, ErrQuoteChanged) || provider.submissions != 0 {
		t.Fatalf("stale approval must stop before submission: %v, submissions %d", err, provider.submissions)
	}
	second, err := s.PreviewBooking(ctx, "owner", request, "revised_quote")
	if err != nil || second.Quote.AmountMinor != 6000 || second.ID == first.ID || second.Digest == first.Digest {
		t.Fatalf("revised offer must require new approval: %+v, %v", second, err)
	}
	approval := ConfirmRequest{ProposalID: second.ID, Digest: second.Digest, IdempotencyKey: "second_approval"}
	if _, err := s.ConfirmBooking(ctx, "another_owner", approval); !errors.Is(err, ErrNotFound) {
		t.Fatalf("approval is owner scoped: %v", err)
	}
	if _, err := s.ConfirmBooking(ctx, "owner", ConfirmRequest{ProposalID: second.ID, Digest: first.Digest, IdempotencyKey: "stale_digest"}); !errors.Is(err, ErrDigestMismatch) {
		t.Fatalf("old approval must not authorize the replacement: %v", err)
	}
	if provider.submissions != 0 {
		t.Fatal("no eligible confirmation was accepted")
	}
	result, err := s.ConfirmBooking(ctx, "owner", approval)
	if err != nil || result.State != "succeeded" || result.Receipt == nil || result.Receipt.AmountMinor != 6000 ||
		result.Receipt.Currency != "CNY" || result.Receipt.QuoteVersion != "v2" || result.Receipt.OrderID == "" || result.Receipt.PaymentID == "" {
		t.Fatalf("lost reply must be reconciled from the sandbox receipt: %+v, %v", result, err)
	}
	if result.ApprovedAt.Before(second.CreatedAt) || result.VerifiedAt == nil || result.VerifiedAt.Before(result.ApprovedAt) {
		t.Fatalf("quote, approval, and receipt timestamps are out of order: %+v", result)
	}
	approval.IdempotencyKey = "different_retry_key"
	replayed, err := s.ConfirmBooking(ctx, "owner", approval)
	if err != nil || replayed.ID != result.ID || provider.submissions != 1 || len(provider.bookings) != 1 {
		t.Fatalf("confirmation replay changed the order or charged again: %+v, %v", replayed, err)
	}
}

func TestBookingUncertainIntentFencesCompetingQuotesAndRequiresExactSettledReceipt(t *testing.T) {
	ctx := context.Background()
	s, _ := testService()
	request := BookingRequest{IntentID: "fixture-intent", ActivityID: "fixture-museum", StartsAt: s.now().Add(48 * time.Hour), Guests: 2}
	provider := &testBookingProvider{quote: BookingQuote{
		ID: "fixture-quote", Version: "v1", Request: request, Title: "Workshop", Currency: "CNY", AmountMinor: 8500,
		Cancellation: "Refund before the start date", ExpiresAt: s.now().Add(time.Minute),
	}, bookings: map[string]BookingReceipt{}, loseReply: true, hideReceipt: true}
	s.SetBookingProvider(provider, allowTestBooking)
	first, err := s.PreviewBooking(ctx, "owner", request, "first_quote")
	if err != nil {
		t.Fatal(err)
	}
	second, err := s.PreviewBooking(ctx, "owner", request, "competing_quote")
	if err != nil || second.ID == first.ID {
		t.Fatalf("expected a competing proposal: %v", err)
	}
	before, err := s.ConfirmBooking(ctx, "owner", ConfirmRequest{ProposalID: first.ID, Digest: first.Digest, IdempotencyKey: "first_confirmation"})
	if !errors.Is(err, ErrUncertain) || before.State != "unknown" || provider.submissions != 1 {
		t.Fatalf("expected one uncertain payment: %+v, %v", before, err)
	}
	provider.quote.Version, provider.quote.AmountMinor = "v2", 9999
	fresh, err := s.PreviewBooking(ctx, "owner", request, "fresh_quote")
	if err != nil || fresh.ID != first.ID || fresh.OperationID != before.ID {
		t.Fatalf("fresh preview skipped the outstanding operation: %+v, %v", fresh, err)
	}
	otherIntent := request
	otherIntent.IntentID = "different-intent"
	if _, err := s.PreviewBooking(ctx, "owner", otherIntent, "fresh_intent"); !errors.Is(err, ErrBookingIntentInUse) {
		t.Fatalf("renaming an uncertain purchase bypassed the fence: %v", err)
	}
	_, err = s.ConfirmBooking(ctx, "owner", ConfirmRequest{ProposalID: second.ID, Digest: second.Digest, IdempotencyKey: "competing_confirmation"})
	if !errors.Is(err, ErrBookingIntentInUse) || provider.submissions != 1 {
		t.Fatalf("existing competing proposal bypassed the intent fence: %v", err)
	}
	provider.hideReceipt = false
	settled := provider.bookings[before.ID]
	for _, change := range []func(*BookingReceipt){
		func(r *BookingReceipt) { r.OperationID = "unrelated-operation" },
		func(r *BookingReceipt) { r.PaymentState = "pending" },
		func(r *BookingReceipt) { r.OrderState = "pending" },
	} {
		wrong := settled
		change(&wrong)
		provider.bookings[before.ID] = wrong
		received, err := s.GetBookingOperation(ctx, "owner", before.ID)
		if err != nil || received.State != "unknown" || received.Receipt != nil {
			t.Fatalf("inexact receipt marked the purchase complete: %+v, %v", received, err)
		}
	}
	provider.bookings[before.ID] = settled
	result, err := s.GetBookingOperation(ctx, "owner", before.ID)
	if err != nil || result.State != "succeeded" || provider.submissions != 1 {
		t.Fatalf("independent receipt did not recover the singular purchase: %+v, %v", result, err)
	}
	provider.quote.Version, provider.quote.AmountMinor = "v1", 8500
	if _, err := s.PreviewBooking(ctx, "owner", otherIntent, "replayed_provider_quote"); !errors.Is(err, ErrBookingIntentInUse) {
		t.Fatalf("a new intent could reuse an already settled provider quote: %v", err)
	}
}

func TestBookingOwnerInvalidationAfterQuotePreventsDispatch(t *testing.T) {
	ctx := context.Background()
	s, _ := testService()
	request := BookingRequest{IntentID: "fixture-intent", ActivityID: "fixture-museum", StartsAt: s.now().Add(48 * time.Hour), Guests: 2}
	provider := &testBookingProvider{quote: BookingQuote{
		ID: "fixture-quote", Version: "v1", Request: request, Title: "Workshop", Currency: "CNY", AmountMinor: 8500,
		Cancellation: "Refund before the start date", ExpiresAt: s.now().Add(time.Minute),
	}, bookings: map[string]BookingReceipt{}}
	deleted := false
	s.SetBookingProvider(provider, func(_ context.Context, _ string, action func() error) error {
		if deleted {
			return ErrPermissionRequired
		}
		return action()
	})
	preview, err := s.PreviewBooking(ctx, "owner", request, "preview")
	if err != nil {
		t.Fatal(err)
	}
	provider.onQuote = func() { deleted = true }
	op, err := s.ConfirmBooking(ctx, "owner", ConfirmRequest{ProposalID: preview.ID, Digest: preview.Digest, IdempotencyKey: "confirm"})
	if !errors.Is(err, ErrBookingNotDispatched) || op.State != "not_dispatched" || provider.submissions != 0 {
		t.Fatalf("operation crossed owner invalidation: %+v, %v", op, err)
	}
	if _, err := s.GetBookingOperation(ctx, "owner", op.ID); !errors.Is(err, ErrPermissionRequired) {
		t.Fatalf("deleted owner retained receipt access: %v", err)
	}
}
