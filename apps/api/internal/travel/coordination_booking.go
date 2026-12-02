package travel

import (
	"context"
	"time"
)

func (s *Service) coordinationBookable(ctx context.Context, entry coordination) error {
	if entry.Slot == nil || entry.state(s.now(), 0) != "slot_found" {
		return ErrProposalExpired
	}
	if s.checkCoordinationGrant == nil {
		return ErrUnavailable
	}
	for i, member := range entry.Owners {
		if s.checkCoordinationGrant(ctx, member, entry.Snapshots[i].Revision) != nil {
			return ErrPermissionRequired
		}
	}
	return nil
}

func (s *Service) coordinationBooking(ctx context.Context, entry coordination, member int) (Proposal, Operation, error) {
	if entry.Booking[member].ProposalID == "" {
		return Proposal{}, Operation{}, nil
	}
	store, ok := s.store.(coordinationStore)
	if !ok {
		return Proposal{}, Operation{}, ErrUnavailable
	}
	proposal, operation, err := store.readCoordinationBooking(ctx, entry.Owners[member], entry.Booking[member].ProposalID)
	if err != nil {
		return Proposal{}, Operation{}, err
	}
	if proposal.Calendar == nil || proposal.Calendar.SourceKind != "coordination" || proposal.Calendar.SourceID != entry.ID {
		return Proposal{}, Operation{}, ErrUnavailable
	}
	if proposal.OperationID != "" && (operation.ID == "" || operation.Digest != proposal.Digest || operation.ProposalID != proposal.ID) {
		return Proposal{}, Operation{}, ErrUnavailable
	}
	return proposal, operation, nil
}

func verifiedCoordinationBooking(op Operation) bool {
	return op.State == "succeeded" && op.ReadbackStatus == "verified" && len(op.Items) == 1
}

func (entry coordination) bookingWindow() CalendarRange {
	return CalendarRange{Start: entry.Slot.Start, End: entry.Slot.End, Timezone: entry.Range.Timezone}
}

func recheckCoordinationSlot(ctx context.Context, calendar calendarAvailabilityProvider, owner, revision string, window CalendarRange) error {
	ctx = context.WithValue(ctx, calendarGrantKey{}, revision)
	free, err := calendar.Availability(ctx, owner, window)
	if err != nil {
		return err
	}
	if free.QueriedRange != window || free.GrantRevision != revision || free.Busy == nil || len(free.Busy) != 0 {
		return ErrVersionConflict
	}
	return nil
}

type coordinationEvidenceProvider interface {
	checkCoordinationEvent(context.Context, string, string, string, CalendarRange) error
}

func (s *Service) checkCoordinationReceipt(ctx context.Context, owner, revision string, op Operation, window CalendarRange) error {
	provider, ok := s.calendar.(coordinationEvidenceProvider)
	if !ok {
		return ErrUnavailable
	}
	pinned := context.WithValue(ctx, calendarGrantKey{}, revision)
	return provider.checkCoordinationEvent(pinned, owner, op.Items[0].EventRef, op.ID, window)
}

func (s *Service) resharePinnedSlot(ctx context.Context, store coordinationStore, calendar calendarAvailabilityProvider, owner string, entry coordination) (CoordinationStatus, error) {
	if entry.Slot == nil {
		return CoordinationStatus{}, ErrProposalExpired
	}
	member := entry.member(owner)
	start, _, _ := parseWindow(entry.Slot.Start, entry.Slot.End)
	captured := s.now()
	if !captured.Before(start) {
		return CoordinationStatus{}, ErrProposalExpired
	}
	revision, err := calendar.AvailabilityRevision(ctx, owner)
	if err != nil || revision == "" {
		return CoordinationStatus{}, ErrPermissionRequired
	}
	_, op, err := s.coordinationBooking(ctx, entry, member)
	if err != nil {
		return CoordinationStatus{}, err
	}
	if verifiedCoordinationBooking(op) {
		// Re-attest the original linked event without requiring the owner to
		// remove it just to answer FreeBusy for the other member.
		if err := s.checkCoordinationReceipt(ctx, owner, revision, op, entry.bookingWindow()); err != nil {
			return CoordinationStatus{}, err
		}
	} else if err = recheckCoordinationSlot(ctx, calendar, owner, revision, entry.bookingWindow()); err != nil {
		return CoordinationStatus{}, err
	}
	if s.checkCoordinationGrant(ctx, owner, revision) != nil {
		return CoordinationStatus{}, ErrPermissionRequired
	}
	updated, err := store.updateCoordination(ctx, owner, entry.ID, func(current *coordination) error {
		if current.Revoked || !s.now().Before(current.ExpiresAt) || !s.now().Before(start) {
			return ErrProposalExpired
		}
		if !current.Snapshots[member].CapturedAt.After(entry.Snapshots[member].CapturedAt) {
			current.Snapshots[member] = coordinationSnapshot{Revision: revision, CapturedAt: captured}
			current.Version++
		}
		return nil
	})
	if err != nil {
		return CoordinationStatus{}, err
	}
	return s.projectCoordination(ctx, store, owner, updated)
}

func (s *Service) PreviewCoordinationBooking(ctx context.Context, owner, id string) (Proposal, error) {
	store, ok := s.store.(coordinationStore)
	if !ok {
		return Proposal{}, ErrUnavailable
	}
	entry, err := store.readCoordination(ctx, owner, id)
	if err != nil {
		return Proposal{}, err
	}
	if err := s.coordinationBookable(ctx, entry); err != nil {
		return Proposal{}, err
	}
	location, err := time.LoadLocation(entry.Range.Timezone)
	if err != nil {
		return Proposal{}, ErrUnavailable
	}
	start, _, _ := parseWindow(entry.Slot.Start, entry.Slot.End)
	date := start.In(location).Format(time.DateOnly)
	duration := int(meetingDuration / time.Minute)
	request := CalendarPreviewRequest{
		SourceKind: "coordination", SourceID: id, SourceVersion: 1, CalendarRef: "primary",
		Changes: []CalendarChange{{StopID: "meeting", Action: "create"}},
		Plan: PlanInput{
			StablePlanID: id, Title: "Meeting",
			DateScope: DateScope{Kind: "dated", StartDate: date, EndDate: date, Timezone: entry.Range.Timezone},
			Days: []PlanDay{{ID: date, Date: date, Stops: []PlanStop{{
				ID: "meeting", Title: "Meeting", CandidateRef: id,
				Time:            StopTime{Kind: "fixed", Instant: entry.Slot.Start, Timezone: entry.Range.Timezone},
				DurationMinutes: &duration,
			}}}},
		},
	}
	member := entry.member(owner)
	previous, operation, err := s.coordinationBooking(ctx, entry, member)
	if err != nil {
		return Proposal{}, err
	}
	revision := entry.Snapshots[member].Revision
	sameGrant := entry.Booking[member].GrantRevision == revision
	if operation.ID != "" && calendarOperationPending(operation) && (!sameGrant || !s.now().Before(operation.AuthorizedTill)) {
		// An expired validation checkpoint cannot dispatch. Close the
		// definitely undispatched receipt before accepting a new approval.
		if operation, err = s.Reconcile(ctx, owner, operation.ID); err != nil {
			return Proposal{}, err
		}
	}
	if (operation.ID != "" && operation.State != "failed") ||
		(previous.ID != "" && s.now().Before(previous.ExpiresAt) && operation.ID == "" && sameGrant) {
		return previous, nil
	}
	previewKey := "coordination:" + canonicalHash([]any{id, entry.Slot, previous.ID, revision})
	pinned := context.WithValue(ctx, calendarGrantKey{}, revision)
	proposal, err := s.previewCalendar(pinned, owner, request, previewKey, true)
	if err != nil {
		return Proposal{}, err
	}
	updated, err := store.updateCoordination(ctx, owner, id, func(current *coordination) error {
		if current.state(s.now(), member) != "slot_found" || *current.Slot != *entry.Slot ||
			!sameCoordinationSnapshots(*current, entry) {
			return ErrVersionConflict
		}
		ref := coordinationBookingRef{ProposalID: proposal.ID, GrantRevision: revision}
		if current.Booking[member] != entry.Booking[member] && current.Booking[member] != ref {
			return ErrVersionConflict
		}
		if current.Booking[member] != ref {
			current.Booking[member] = ref
			current.Version++
		}
		return nil
	})
	if err != nil {
		return Proposal{}, err
	}
	if err := s.coordinationBookable(ctx, updated); err != nil {
		return Proposal{}, err
	}
	return proposal, nil
}

func sameCoordinationSnapshots(a, b coordination) bool {
	for i, snapshot := range a.Snapshots {
		if !snapshot.CapturedAt.Equal(b.Snapshots[i].CapturedAt) || snapshot.Revision != b.Snapshots[i].Revision {
			return false
		}
	}
	return true
}

func (s *Service) ConfirmCoordinationBooking(ctx context.Context, owner, id string, request ConfirmRequest) (Operation, error) {
	store, stored := s.store.(coordinationStore)
	calendar, hasCalendar := s.calendar.(calendarAvailabilityProvider)
	if !stored || !hasCalendar {
		return Operation{}, ErrUnavailable
	}
	entry, err := store.readCoordination(ctx, owner, id)
	if err != nil {
		return Operation{}, err
	}
	member := entry.member(owner)
	if request.ProposalID == "" || request.ProposalID != entry.Booking[member].ProposalID {
		return Operation{}, ErrNotFound
	}
	if !validKey(request.IdempotencyKey) {
		return Operation{}, ErrInvalidArguments
	}
	proposal, recorded, err := s.coordinationBooking(ctx, entry, member)
	if err != nil {
		return Operation{}, err
	}
	if proposal.Digest != request.Digest || request.Digest == "" {
		return Operation{}, ErrDigestMismatch
	}
	if recorded.ID != "" && !calendarOperationPending(recorded) {
		return recorded, nil
	}
	if err := s.coordinationBookable(ctx, entry); err != nil {
		return Operation{}, err
	}
	if entry.Booking[member].GrantRevision != entry.Snapshots[member].Revision {
		return Operation{}, ErrPermissionRequired
	}
	var operation Operation
	err = store.withCoordinationDispatch(ctx, entry.Owners, func() error {
		pinned := context.WithValue(ctx, calendarGrantKey{}, entry.Snapshots[member].Revision)
		checkDispatch := func(checkCtx context.Context) error {
			latest, err := store.readCoordination(checkCtx, owner, id)
			if err != nil || latest.Booking[member] != entry.Booking[member] || !sameCoordinationSnapshots(entry, latest) ||
				s.coordinationBookable(checkCtx, latest) != nil {
				return ErrPermissionRequired
			}
			current, err := store.readCoordination(checkCtx, owner, id)
			now := s.now()
			if err != nil || current.Version != latest.Version || current.state(now, member) != "slot_found" ||
				!now.Before(proposal.ExpiresAt) {
				return ErrPermissionRequired
			}
			return nil
		}
		pinned = context.WithValue(pinned, calendarTransportFenceKey{}, checkDispatch)
		var err error
		operation, err = s.confirmCalendar(pinned, owner, request, func(ctx context.Context) error {
			if err := checkDispatch(ctx); err != nil {
				return err
			}
			current, err := store.readCoordination(ctx, owner, id)
			if err != nil {
				return err
			}
			for i, participant := range current.Owners {
				_, booked, err := s.coordinationBooking(ctx, current, i)
				if err != nil {
					return err
				}
				revision := current.Snapshots[i].Revision
				if i != member && verifiedCoordinationBooking(booked) {
					// Verify the already-booked peer's linked event still
					// covers the approved time before writing the other side.
					err = s.checkCoordinationReceipt(ctx, participant, revision, booked, current.bookingWindow())
				} else {
					err = recheckCoordinationSlot(ctx, calendar, participant, revision, current.bookingWindow())
				}
				if err != nil {
					return err
				}
			}
			return checkDispatch(ctx)
		})
		return err
	})
	return operation, err
}

func overlappingUnverifiedBooking(now time.Time, item CalendarItem, previous Operation) bool {
	if item.After == nil {
		return false
	}
	start, end, ok := parseWindow(item.After.Start, item.After.End)
	if !ok {
		return false
	}
	for _, prior := range previous.Items {
		unresolved := prior.State == "started" || prior.State == "uncertain" ||
			prior.State == "pending" && now.Before(previous.AuthorizedTill)
		if !unresolved || prior.After == nil {
			continue
		}
		from, to, ok := parseWindow(prior.After.Start, prior.After.End)
		if ok && start.Before(to) && from.Before(end) {
			return true
		}
	}
	return false
}
