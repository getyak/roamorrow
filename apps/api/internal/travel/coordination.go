package travel

import (
	"context"
	"errors"
	"sort"
	"strings"
	"time"
)

const (
	meetingDuration    = 30 * time.Minute
	availabilityMaxAge = 15 * time.Minute
)

// SetCalendarCoordinationGrantCheck verifies a recorded owner grant without
// refreshing credentials or dispatching a provider operation.
func (s *Service) SetCalendarCoordinationGrantCheck(check func(context.Context, string, string) error) {
	s.checkCoordinationGrant = check
}

func (s *Service) SetCalendarAddressResolver(resolve func(string) (string, error)) {
	s.resolveCoordinationAddress = resolve
}

type CoordinationRequest struct {
	PeerAccountID  string        `json:"peerAccountId,omitempty"`
	PeerAddress    string        `json:"peerAddress,omitempty"`
	Range          CalendarRange `json:"range"`
	IdempotencyKey string        `json:"idempotencyKey"`
}

type CoordinationStatus struct {
	ID              string        `json:"id"`
	Range           CalendarRange `json:"range"`
	State           string        `json:"state"`
	Slot            *BusyWindow   `json:"slot,omitempty"`
	YourBooking     string        `json:"yourBooking"`
	PeerBooking     string        `json:"peerBooking"`
	Organizer       bool          `json:"organizer"`
	YourOperationID string        `json:"yourOperationId,omitempty"`
}

type coordinationSnapshot struct {
	Busy       []BusyWindow `json:"busy"`
	Revision   string       `json:"revision"`
	CapturedAt time.Time    `json:"capturedAt"`
}

type coordinationBookingRef struct {
	ProposalID    string `json:"proposalId"`
	GrantRevision string `json:"grantRevision"`
}

type coordination struct {
	ID          string                    `json:"id"`
	Owners      [2]string                 `json:"owners"`
	Range       CalendarRange             `json:"range"`
	ExpiresAt   time.Time                 `json:"expiresAt"`
	Snapshots   [2]coordinationSnapshot   `json:"snapshots"`
	Slot        *BusyWindow               `json:"slot,omitempty"`
	Calculated  bool                      `json:"calculated"`
	AgentGrants [2]coordinationAgentGrant `json:"agentGrants"`
	Booking     [2]coordinationBookingRef `json:"booking"`
	Revoked     bool                      `json:"revoked"`
	Version     uint64                    `json:"version"`
}

func parseWindow(start, end string) (time.Time, time.Time, bool) {
	from, fromErr := time.Parse(time.RFC3339Nano, start)
	to, toErr := time.Parse(time.RFC3339Nano, end)
	return from, to, fromErr == nil && toErr == nil && to.After(from)
}

func (s *Service) CreateCoordination(ctx context.Context, owner string, request CoordinationRequest) (CoordinationStatus, error) {
	store, ok := s.store.(coordinationStore)
	if !ok || s.calendar == nil || s.checkCoordinationGrant == nil {
		return CoordinationStatus{}, ErrUnavailable
	}
	peer := request.PeerAccountID
	var addressErr error
	if request.PeerAddress != "" {
		if peer != "" || s.resolveCoordinationAddress == nil {
			return CoordinationStatus{}, ErrInvalidArguments
		}
		peer, addressErr = s.resolveCoordinationAddress(request.PeerAddress)
		if addressErr != nil && !errors.Is(addressErr, ErrProposalExpired) {
			return CoordinationStatus{}, addressErr
		}
	}
	if owner == "" || peer == "" || peer == owner || len(peer) > 128 || strings.TrimSpace(peer) != peer ||
		!validKey(request.IdempotencyKey) || ValidateCalendarRange(request.Range) != nil {
		return CoordinationStatus{}, ErrInvalidArguments
	}
	start, end, _ := parseWindow(request.Range.Start, request.Range.End)
	request.Range.Start = start.UTC().Format(time.RFC3339Nano)
	request.Range.End = end.UTC().Format(time.RFC3339Nano)
	id := "calcoord_" + canonicalHash([2]string{owner, request.IdempotencyKey})[:32]
	prior, err := store.readCoordination(ctx, owner, id)
	if err == nil {
		if prior.Owners != [2]string{owner, peer} || prior.Range != request.Range {
			return CoordinationStatus{}, ErrIdempotencyConflict
		}
		return s.projectCoordination(ctx, store, owner, prior)
	}
	if !errors.Is(err, ErrNotFound) {
		return CoordinationStatus{}, err
	}
	if addressErr != nil {
		return CoordinationStatus{}, addressErr
	}
	now := s.now()
	if start.After(now.Add(14*24*time.Hour)) || end.Before(now.Add(meetingDuration)) || end.Sub(start) < meetingDuration {
		return CoordinationStatus{}, ErrInvalidArguments
	}
	draft := coordination{ID: id, Owners: [2]string{owner, peer}, Range: request.Range,
		ExpiresAt: now.Add(7 * 24 * time.Hour), Version: 1}
	if end.Before(draft.ExpiresAt) {
		draft.ExpiresAt = end
	}
	entry, err := store.createCoordination(ctx, owner, draft, now)
	if err != nil {
		return CoordinationStatus{}, err
	}
	if entry.Owners != draft.Owners || entry.Range != draft.Range {
		return CoordinationStatus{}, ErrIdempotencyConflict
	}
	return s.projectCoordination(ctx, store, owner, entry)
}

func (entry coordination) state(now time.Time, member int) string {
	switch {
	case entry.Revoked:
		return "revoked"
	case !now.Before(entry.ExpiresAt):
		return "expired"
	case entry.Calculated && entry.Snapshots[0].fresh(now) && entry.Snapshots[1].fresh(now):
		if entry.Slot != nil {
			start, _, _ := parseWindow(entry.Slot.Start, entry.Slot.End)
			if start.Before(now) {
				return "refresh_required"
			}
			return "slot_found"
		}
		return "no_slot"
	case entry.Snapshots[member].fresh(now):
		return "awaiting_peer"
	default:
		return "awaiting_your_availability"
	}
}

func (snapshot coordinationSnapshot) fresh(now time.Time) bool {
	return snapshot.Revision != "" && now.Before(snapshot.CapturedAt.Add(availabilityMaxAge))
}

func (entry coordination) member(owner string) int {
	if entry.Owners[0] == owner {
		return 0
	}
	return 1 // The store has already verified membership.
}

func (s *Service) GetCoordination(ctx context.Context, owner, id string) (CoordinationStatus, error) {
	store, ok := s.store.(coordinationStore)
	if !ok {
		return CoordinationStatus{}, ErrUnavailable
	}
	entry, err := store.readCoordination(ctx, owner, id)
	if err != nil {
		return CoordinationStatus{}, err
	}
	return s.projectCoordination(ctx, store, owner, entry)
}

func (s *Service) projectCoordination(ctx context.Context, store coordinationStore, owner string, entry coordination) (CoordinationStatus, error) {
	member := entry.member(owner)
	booking := [2]string{"pending_confirmation", "pending_confirmation"}
	var yourOperationID string
	for i, ref := range entry.Booking {
		if ref.ProposalID == "" {
			continue
		}
		_, op, err := s.coordinationBooking(ctx, entry, i)
		if err != nil {
			return CoordinationStatus{}, err
		}
		if op.ID == "" {
			continue
		}
		if i == member {
			yourOperationID = op.ID
		}
		switch {
		case op.State == "succeeded" && op.ReadbackStatus == "verified":
			booking[i] = "booked"
		case op.State == "failed":
			booking[i] = "failed"
		default:
			booking[i] = "unverified"
		}
	}
	result := CoordinationStatus{
		ID: entry.ID, Range: entry.Range, State: entry.state(s.now(), member),
		YourBooking: booking[member], PeerBooking: booking[1-member],
		Organizer: member == 0, YourOperationID: yourOperationID,
	}
	if result.State != "slot_found" && result.State != "no_slot" {
		return result, nil
	}
	if s.checkCoordinationGrant == nil {
		return CoordinationStatus{}, ErrUnavailable
	}
	for i, member := range entry.Owners {
		if s.checkCoordinationGrant(ctx, member, entry.Snapshots[i].Revision) != nil {
			result.State = "refresh_required"
			return result, nil
		}
	}
	latest, err := store.readCoordination(ctx, owner, entry.ID)
	if err != nil {
		return CoordinationStatus{}, err
	}
	if latest.Version != entry.Version {
		return CoordinationStatus{}, ErrVersionConflict
	}
	result.State = latest.state(s.now(), latest.member(owner))
	if result.State == "slot_found" {
		result.Slot = latest.Slot
	}
	return result, nil
}

// ShareCoordination reads only the authenticated member's calendar. The other
// member must independently perform the same action for the pinned window.
func (s *Service) ShareCoordination(ctx context.Context, owner, id string) (CoordinationStatus, error) {
	store, stored := s.store.(coordinationStore)
	calendar, hasCalendar := s.calendar.(calendarAvailabilityProvider)
	if !stored || !hasCalendar || s.checkCoordinationGrant == nil {
		return CoordinationStatus{}, ErrUnavailable
	}
	entry, err := store.readCoordination(ctx, owner, id)
	if err != nil {
		return CoordinationStatus{}, err
	}
	if entry.Revoked || !s.now().Before(entry.ExpiresAt) {
		return CoordinationStatus{}, ErrProposalExpired
	}
	member := entry.member(owner)
	checkActive := func(checkCtx context.Context) error {
		current, err := store.readCoordination(checkCtx, owner, id)
		if err != nil || current.Revoked || !s.now().Before(current.ExpiresAt) {
			return ErrPermissionRequired
		}
		return nil
	}
	ctx = context.WithValue(ctx, calendarTransportFenceKey{}, checkActive)
	// An ordinary retry reuses the same existing consent snapshot. Recheck its
	// provider revision before accepting it as current.
	if entry.Snapshots[member].fresh(s.now()) {
		if s.checkCoordinationGrant(ctx, owner, entry.Snapshots[member].Revision) == nil && entry.state(s.now(), member) != "refresh_required" {
			return s.projectCoordination(ctx, store, owner, entry)
		}
	}
	if entry.Booking[0].ProposalID != "" || entry.Booking[1].ProposalID != "" {
		return s.resharePinnedSlot(ctx, store, calendar, owner, entry)
	}
	captured := s.now()
	availability, err := calendar.Availability(ctx, owner, entry.Range)
	if err != nil {
		return CoordinationStatus{}, err
	}
	if availability.GrantRevision == "" || availability.QueriedRange != entry.Range || availability.Busy == nil || len(availability.Busy) > 2048 {
		return CoordinationStatus{}, ErrUnavailable
	}
	if s.checkCoordinationGrant(ctx, owner, availability.GrantRevision) != nil {
		return CoordinationStatus{}, ErrPermissionRequired
	}
	updated, err := store.updateCoordination(ctx, owner, id, func(current *coordination) error {
		now := s.now()
		if current.Revoked || !now.Before(current.ExpiresAt) {
			return ErrProposalExpired
		}
		if current.Booking[0].ProposalID != "" || current.Booking[1].ProposalID != "" {
			return nil
		}
		// A retry cannot overwrite a fresher sample by the same member. It can
		// combine with an independently committed sample from the other member.
		if current.Snapshots[member].CapturedAt.After(entry.Snapshots[member].CapturedAt) {
			return nil
		}
		current.Snapshots[member] = coordinationSnapshot{
			Busy: availability.Busy, Revision: availability.GrantRevision, CapturedAt: captured,
		}
		current.Version++
		current.Calculated = false
		current.Slot = nil
		if !current.Snapshots[0].fresh(now) || !current.Snapshots[1].fresh(now) {
			return nil
		}
		// The previous calculation dropped its source intervals. The other
		// member must actively reshare before another calculation.
		if current.Snapshots[1-member].Busy == nil {
			current.Snapshots[1-member] = coordinationSnapshot{}
			return nil
		}
		slot, err := firstCommonSlot(current.Range, now, current.Snapshots[0].Busy, current.Snapshots[1].Busy)
		if err != nil {
			return err
		}
		current.Slot = slot
		current.Calculated = true
		current.Snapshots[0].Busy = nil
		current.Snapshots[1].Busy = nil
		return nil
	})
	if err != nil {
		return CoordinationStatus{}, err
	}
	return s.projectCoordination(ctx, store, owner, updated)
}

func (s *Service) RevokeCoordination(ctx context.Context, owner, id string) (CoordinationStatus, error) {
	store, ok := s.store.(coordinationStore)
	if !ok {
		return CoordinationStatus{}, ErrUnavailable
	}
	entry, err := store.updateCoordination(ctx, owner, id, func(current *coordination) error {
		if current.Revoked {
			return nil
		}
		current.Revoked = true
		current.Slot = nil
		current.Snapshots = [2]coordinationSnapshot{}
		current.AgentGrants = [2]coordinationAgentGrant{}
		current.Version++
		return nil
	})
	if err != nil {
		return CoordinationStatus{}, err
	}
	return s.projectCoordination(ctx, store, owner, entry)
}

func firstCommonSlot(window CalendarRange, now time.Time, first, second []BusyWindow) (*BusyWindow, error) {
	cursor, end, ok := parseWindow(window.Start, window.End)
	if !ok {
		return nil, ErrInvalidArguments
	}
	if now.After(cursor) {
		cursor = now
	}
	cursor = ceilSecond(cursor)
	type interval struct{ start, end time.Time }
	busy := make([]interval, 0, len(first)+len(second))
	for _, windows := range [][]BusyWindow{first, second} {
		for _, item := range windows {
			start, finish, ok := parseWindow(item.Start, item.End)
			if !ok {
				return nil, ErrUnavailable
			}
			busy = append(busy, interval{start, finish})
		}
	}
	sort.Slice(busy, func(i, j int) bool { return busy[i].start.Before(busy[j].start) })
	for _, item := range busy {
		if !item.start.Before(end) || !cursor.Add(meetingDuration).After(item.start) {
			break
		}
		if item.end.After(cursor) {
			cursor = ceilSecond(item.end)
		}
	}
	finish := cursor.Add(meetingDuration)
	if finish.After(end) {
		return nil, nil
	}
	return &BusyWindow{
		Start: cursor.UTC().Format(time.RFC3339Nano),
		End:   finish.UTC().Format(time.RFC3339Nano),
	}, nil
}

func ceilSecond(value time.Time) time.Time {
	if value.Nanosecond() > 0 {
		return value.Truncate(time.Second).Add(time.Second)
	}
	return value
}
