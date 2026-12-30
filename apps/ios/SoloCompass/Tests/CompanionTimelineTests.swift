import XCTest
@testable import SoloCompass

final class CompanionTimelineTests: XCTestCase {
    func testMeasuredTailKeepsEveryHistoryTargetExactlyOnce() {
        let limit = CompanionTimeline.Projection.measuredRowCount
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let messages = (0..<5_000).map {
            CompanionHomeEntry(role: .companion, text: String($0), createdAt: start.addingTimeInterval(Double($0)))
        }
        let invite = CompanionHomeInvite(placeID: "one", placeName: "Bookshop", date: start.addingTimeInterval(10_000),
                                         createdAt: start.addingTimeInterval(4_996.5), durationMinutes: 30, people: [], note: "")
        for count in [0, 1, limit - 1, limit, limit + 1, 11, 12, 13, 4_999, 5_000] {
            let projection = CompanionTimeline.Projection(entries: Array(messages.prefix(count)), invites: count > 13 ? [invite] : [])
            let history = projection.historyRowIDs
            let recent = projection.recentRowIDs
            XCTAssertEqual(Array(history) + Array(recent), projection.rowIDs)
            XCTAssertEqual(recent.count, min(limit, projection.rowIDs.count))
            for id in [history.first, history.last, recent.first, "stream-bottom", "message:missing", nil] {
                let parts = projection.history(focusing: id)
                let fullHistory = Array(parts.before) + Array(parts.focus) + Array(parts.after)
                XCTAssertEqual(fullHistory, Array(history))
                if let id, history.contains(id) {
                    XCTAssertEqual(Array(parts.focus), [id])
                } else {
                    XCTAssertTrue(parts.focus.isEmpty)
                }
            }
            if let older = history.last, let newer = recent.first {
                XCTAssertEqual(projection.readingAnchor(visibleIDs: [newer, older], retaining: nil), newer)
                XCTAssertEqual(projection.readingAnchor(visibleIDs: [newer, older], retaining: older), older)
                XCTAssertNotNil(projection.event(forID: older))
                XCTAssertNotNil(projection.event(forID: newer))
            }
            if count > 13 { XCTAssertTrue(recent.contains("invite:\(invite.id)")) }
        }
    }

    func testPassiveRepliesKeepExistingRecentRowsInTheirParentUntilTheNextTurn() {
        let limit = CompanionTimeline.Projection.measuredRowCount
        var entries = (0..<24).map { CompanionHomeEntry(role: .user, text: String($0)) }
        let original = CompanionTimeline.Projection(entries: entries)
        var projection = original
        for index in 0..<limit {
            entries.append(CompanionHomeEntry(role: .companion, text: String(index)))
            projection = .init(entries: entries, previous: projection)
            XCTAssertEqual(original.historyRowIDs, projection.historyRowIDs)
            XCTAssertEqual(original.recentRowIDs.first, projection.recentRowIDs.first)
        }
        entries[24].text = "edited"
        projection = .init(entries: entries, previous: projection)
        XCTAssertEqual(original.historyRowIDs, projection.historyRowIDs)
        var burst = entries
        burst.append(CompanionHomeEntry(role: .companion, text: "overflow"))
        XCTAssertEqual(CompanionTimeline.Projection(entries: burst, previous: projection).recentRowIDs.count, limit)
        entries.append(CompanionHomeEntry(role: .user, text: "another turn"))
        XCTAssertEqual(CompanionTimeline.Projection(entries: entries, previous: projection).recentRowIDs.count, limit)
    }

    func testSyncedUserMessagePreservesTheLocalReadingPositionAndRecentRows() {
        let limit = CompanionTimeline.Projection.measuredRowCount
        var entries = (0...limit).map { CompanionHomeEntry(role: .companion, text: String($0)) }
        let original = CompanionTimeline.Projection(entries: entries, revision: 1)
        entries.append(.init(role: .user, text: "other device", importedFromAccount: true, status: .delivered))
        let synced = CompanionTimeline.Projection(entries: entries, previous: original, revision: 2)
        XCTAssertEqual(synced.change.contentRevision, 2)
        XCTAssertFalse(synced.change.hasUserAction)
        XCTAssertEqual(synced.change.userActionRevision, original.change.userActionRevision)
        XCTAssertEqual(synced.historyRowIDs, original.historyRowIDs)
        XCTAssertEqual(synced.recentRowIDs.first, original.recentRowIDs.first)

        entries.append(.init(role: .user, text: "local"))
        let sent = CompanionTimeline.Projection(entries: entries, previous: synced, revision: 3)
        XCTAssertTrue(sent.change.hasUserAction)
        XCTAssertEqual(sent.change.userActionRevision, 3)
        XCTAssertEqual(sent.recentRowIDs.count, limit)
    }

    func testRouteReplyIndexMatchesStoredOrderAndBelongsToOneProjection() {
        let turn = CompanionHomeEntry(role: .user, text: "Go", createdAt: .distantFuture)
        let another = CompanionHomeEntry(role: .user, text: "Again", createdAt: .distantPast)
        let plain = CompanionHomeEntry(role: .companion, text: "Text only", replyToID: turn.id)
        var first = CompanionHomeEntry(role: .companion, text: "First saved reply", createdAt: .distantFuture,
            nearbyRouteCard: .init(id: turn.id), replyToID: turn.id)
        let second = CompanionHomeEntry(role: .companion, text: "Earlier date", createdAt: .distantPast,
            nearbyRouteCard: .init(id: turn.id), replyToID: turn.id)
        let old = CompanionTimeline.Projection(entries: [turn, plain, first, second, another])
        XCTAssertEqual(old.latestUserID, another.id)
        XCTAssertEqual(old.nearbyReply(for: turn.id), first)
        XCTAssertTrue(old.hasNearbyReply(for: turn.id))
        XCTAssertNil(old.nearbyReply(for: another.id))
        first.nearbyRouteCard = nil
        let updated = CompanionTimeline.Projection(entries: [turn, first, second], previous: old, revision: 1)
        XCTAssertEqual(updated.nearbyReply(for: turn.id), second)
        XCTAssertEqual(updated.latestUserID, turn.id)
        let cleared = CompanionTimeline.Projection(entries: [], previous: updated, revision: 2)
        XCTAssertFalse(cleared.hasNearbyReply(for: turn.id))
        XCTAssertNil(cleared.latestUserID)
        XCTAssertEqual(old.nearbyReply(for: turn.id)?.id, first.id)
    }

    func testFailureDetailsStayOnTheFailedOutgoingTurnOnly() {
        let first = CompanionHomeEntry(role: .user, text: "First", status: .failed)
        let next = CompanionHomeEntry(role: .user, text: "Second", status: .queued)
        let incoming = CompanionHomeEntry(role: .companion, text: "Answer", status: .failed)
        let projection = CompanionTimeline.Projection(entries: [first, next, incoming])
        XCTAssertEqual(projection.failedReplyID(for: first.id), first.id)
        XCTAssertNil(projection.failedReplyID(for: next.id))
        XCTAssertNil(projection.failedReplyID(for: incoming.id))
        XCTAssertNil(projection.failedReplyID(for: nil))
        XCTAssertNil(projection.failedReplyID(for: UUID()))

        var retried = first
        retried.status = .delivered
        let updated = CompanionTimeline.Projection(entries: [retried], previous: projection, revision: 1)
        XCTAssertNil(updated.failedReplyID(for: first.id))
    }

    func testMobileDateSeparatorsIgnoreSameDayGapsAndRespectMidnight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let evening = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 22)))
        let first = CompanionHomeEntry(role: .user, text: "First", createdAt: evening)
        let later = CompanionHomeEntry(role: .user, text: "Later", createdAt: evening.addingTimeInterval(90 * 60))
        let tomorrow = CompanionHomeEntry(role: .user, text: "Tomorrow", createdAt: evening.addingTimeInterval(130 * 60))
        let projection = CompanionTimeline.Projection(entries: [later, tomorrow, first], calendar: calendar)
        XCTAssertEqual(projection.dayStartIDs, [first.id, tomorrow.id])
        XCTAssertEqual(projection.timestampIDs, [first.id, later.id, tomorrow.id])
    }

    func testLightweightRowIdentityResolvesOnlyItsFrozenProjection() {
        let date = Date(timeIntervalSince1970: 10)
        let message = CompanionHomeEntry(role: .companion, text: "original", createdAt: date)
        var draft = invite(at: date)
        draft.id = message.id
        let original = CompanionTimeline.Projection(entries: [message], invites: [draft])
        var changed = message
        changed.text = "updated"
        let later = CompanionHomeEntry(role: .user, text: "later", createdAt: date.addingTimeInterval(1))
        let updated = CompanionTimeline.Projection(entries: [changed, later], invites: [draft], previous: original, revision: 1)

        XCTAssertEqual(original.rowIDs, ["message:\(message.id)", "invite:\(message.id)"])
        XCTAssertEqual(Set(original.rowIDs).count, original.rowIDs.count)
        XCTAssertEqual(original.rowIDs.compactMap { original.event(forID: $0) }, original.events)
        XCTAssertEqual(updated.rowIDs.compactMap { updated.event(forID: $0) }, updated.events)
        XCTAssertEqual(original.event(forID: "message:\(message.id)"), .message(message))
        XCTAssertEqual(updated.event(forID: "message:\(message.id)"), .message(changed))
        XCTAssertEqual(original.event(forID: "invite:\(message.id)"), .invite(draft))
        XCTAssertNil(original.event(forID: "message:\(later.id)"))
        XCTAssertNil(updated.event(forID: "missing"))
        XCTAssertEqual(updated.readingAnchor(visibleIDs: original.rowIDs, retaining: original.rowIDs.first), original.rowIDs.first)
    }

    private func invite(at time: Date?) -> CompanionHomeInvite {
        .init(placeID: "place", placeName: "本机地点", date: Date(timeIntervalSince1970: 9_999),
              createdAt: time, durationMinutes: 30, people: [], note: "")
    }

    func testInvitesUseCreationTimeRatherThanFutureMeetingTime() {
        let first = CompanionHomeEntry(role: .user, text: "先说的话", createdAt: Date(timeIntervalSince1970: 10))
        let last = CompanionHomeEntry(role: .companion, text: "后来的回应", createdAt: Date(timeIntervalSince1970: 30))
        let draft = invite(at: Date(timeIntervalSince1970: 20))
        let result = CompanionTimeline.events(entries: [first, last], invites: [draft])
        XCTAssertEqual(result.map(\.id), ["message:\(first.id)", "invite:\(draft.id)", "message:\(last.id)"])
    }

    func testLegacyInvitesHaveStablePositionWithoutInventedTimestamp() {
        let old = invite(at: nil)
        let message = CompanionHomeEntry(role: .user, text: "已有记录", createdAt: Date(timeIntervalSince1970: 10))
        let result = CompanionTimeline.events(entries: [message], invites: [old])
        XCTAssertEqual(result.first?.id, "invite:\(old.id)")
        XCTAssertNil(result.first?.createdAt)
        XCTAssertEqual(result, CompanionTimeline.events(entries: [message], invites: [old]))
    }

    func testRetryResponseUsesActualArrivalTimeAndKeepsOriginalAssociation() {
        let earlier = CompanionHomeEntry(role: .user, text: "旧问题", createdAt: Date(timeIntervalSince1970: 10))
        let later = CompanionHomeEntry(role: .user, text: "新问题", createdAt: Date(timeIntervalSince1970: 20))
        let retry = CompanionHomeEntry(role: .companion, text: "后来才到的回应", createdAt: Date(timeIntervalSince1970: 30), replyToID: earlier.id)
        let result = CompanionTimeline.events(entries: [earlier, retry, later], invites: [])
        XCTAssertEqual(result.map(\.id), ["message:\(earlier.id)", "message:\(later.id)", "message:\(retry.id)"])
        XCTAssertEqual(CompanionTimeline.replyContext(for: retry, in: result), earlier.text)
    }

    func testEqualTimestampsKeepMessageOrderAndSeparateIdentityNamespaces() {
        let date = Date(timeIntervalSince1970: 10)
        let first = CompanionHomeEntry(role: .user, text: "原话", createdAt: date)
        let second = CompanionHomeEntry(role: .companion, text: "回应", createdAt: date, replyToID: first.id)
        var draft = invite(at: date)
        draft.id = first.id
        let result = CompanionTimeline.events(entries: [first, second], invites: [draft])
        XCTAssertEqual(result.map(\.id), ["message:\(first.id)", "message:\(second.id)", "invite:\(first.id)"])
        XCTAssertNil(CompanionTimeline.replyContext(for: second, in: result))
    }

    func testVisibleAnchorUsesCachedOrderAndPreservesHistoryWhenVisibilityIsTransient() {
        let first = CompanionHomeEntry(role: .user, text: "first", createdAt: Date(timeIntervalSince1970: 10))
        let tall = CompanionHomeEntry(role: .companion, text: String(repeating: "long message ", count: 5_000), createdAt: Date(timeIntervalSince1970: 20))
        let last = CompanionHomeEntry(role: .user, text: "last", createdAt: Date(timeIntervalSince1970: 30))
        var draft = invite(at: Date(timeIntervalSince1970: 25)); draft.id = first.id
        let projection = CompanionTimeline.Projection(entries: [last, first, tall], invites: [draft])
        let old = "message:\(first.id)", middle = "message:\(tall.id)", newest = "message:\(last.id)"
        XCTAssertEqual(projection.readingAnchor(visibleIDs: [middle, newest], retaining: nil), newest)
        XCTAssertEqual(projection.readingAnchor(visibleIDs: [newest, middle], retaining: nil), newest)
        XCTAssertEqual(projection.readingAnchor(visibleIDs: [newest, middle], retaining: middle), middle)
        XCTAssertEqual(projection.readingAnchor(visibleIDs: [middle], retaining: old), middle)
        XCTAssertEqual(projection.readingAnchor(visibleIDs: [old, "invite:\(draft.id)"], retaining: nil), "invite:\(draft.id)")
        XCTAssertEqual(projection.readingAnchor(visibleIDs: [], retaining: middle), middle)
        XCTAssertEqual(projection.readingAnchor(visibleIDs: ["unknown"], retaining: middle), middle)
        XCTAssertNil(projection.readingAnchor(visibleIDs: [], retaining: nil))
    }
}
