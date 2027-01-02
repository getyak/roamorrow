import CoreLocation
import XCTest
@testable import SoloCompass

final class CompanionPlacePresentationTests: XCTestCase {
    func testUnknownProseUsesDisclosureWhileChineseAndProperNamesStayOriginal() {
        let unknown = "Mina's unverified moon-view stop 491"
        let otherUnknown = "A previously unseen place with no reviewed translation 827"
        let disclosure = CompanionPlacePresentation.summary(unknown, chinese: true)
        XCTAssertFalse(disclosure.isEmpty)
        XCTAssertNotEqual(disclosure, unknown)
        XCTAssertEqual(disclosure, CompanionPlacePresentation.summary(otherUnknown, chinese: true),
                       "Unknown source prose needs a generic original-material disclosure, not invented facts.")
        XCTAssertFalse(disclosure.contains("491"))
        XCTAssertFalse(disclosure.contains("827"))

        let chinese = "林同学说，Sister Srey 靠窗的地方很安静。"
        XCTAssertEqual(CompanionPlacePresentation.summary(chinese, chinese: true), chinese)
        XCTAssertEqual(CompanionPlacePresentation.summary(unknown, chinese: false), unknown)
        XCTAssertEqual(CompanionPlacePresentation.cityName(code: "unlisted-\(UUID())", fallback: "Mina & Jun's stop"),
                       "Mina & Jun's stop", "An unknown place name must stay as supplied.")
    }

    func testDistanceLabelsDistinguishGPSAndMapCenterWithoutInventingWalkingTime() throws {
        let origin = CLLocationCoordinate2D(latitude: 18.785, longitude: 98.985)
        let destination = CLLocationCoordinate2D(latitude: 18.786, longitude: 98.985)
        let gps = try XCTUnwrap(CompanionPlacePresentation.distance(to: destination, from: origin, usesGPS: true))
        let center = try XCTUnwrap(CompanionPlacePresentation.distance(to: destination, from: origin, usesGPS: false))
        XCTAssertNotEqual(gps, center)
        XCTAssertTrue(gps.contains("距你") || gps.lowercased().contains("you"))
        XCTAssertTrue(center.contains("地图中心") || center.lowercased().contains("map center"))
        for label in [gps, center] {
            XCTAssertTrue(label.contains("直线") || label.lowercased().contains("straight"))
            XCTAssertNil(label.range(of: #"\d+\s*(分钟|mins?\b|minutes?\b)"#,
                                     options: [.regularExpression, .caseInsensitive]),
                         "Coordinate distance alone cannot supply a walking-time estimate.")
        }

        let invalid: [CLLocationCoordinate2D?] = [
            nil,
            CLLocationCoordinate2D(latitude: 91, longitude: 98.985),
            CLLocationCoordinate2D(latitude: 18.785, longitude: 181),
            CLLocationCoordinate2D(latitude: .nan, longitude: 98.985),
            CLLocationCoordinate2D(latitude: 18.785, longitude: .infinity),
        ]
        for coordinate in invalid {
            for usesGPS in [true, false] {
                XCTAssertNil(CompanionPlacePresentation.distance(to: coordinate, from: origin, usesGPS: usesGPS))
                XCTAssertNil(CompanionPlacePresentation.distance(to: destination, from: coordinate, usesGPS: usesGPS))
            }
        }
    }

    func testDistanceAmountIsTheMeasurementAloneAndNeverInventsWalkingTime() throws {
        let origin = CLLocationCoordinate2D(latitude: 18.785, longitude: 98.985)
        let destination = CLLocationCoordinate2D(latitude: 18.786, longitude: 98.985)
        let amount = try XCTUnwrap(CompanionPlacePresentation.distanceAmount(to: destination, from: origin))
        XCTAssertTrue(amount.contains("m") || amount.contains("米"))
        XCTAssertNil(amount.range(of: #"\d+\s*(分钟|mins?\b|minutes?\b)"#,
                                   options: [.regularExpression, .caseInsensitive]),
                     "Coordinate distance alone cannot supply a walking-time estimate.")
        XCTAssertNil(CompanionPlacePresentation.distanceAmount(to: nil, from: origin))
        XCTAssertNil(CompanionPlacePresentation.distanceAmount(
            to: destination, from: CLLocationCoordinate2D(latitude: 91, longitude: 98.985)))
    }

    func testFocusPreservesTheMapMeasurementWithoutImplyingGPSOrWalkingTime() throws {
        let center = CLLocationCoordinate2D(latitude: 35.659, longitude: 139.7)
        let destination = CLLocationCoordinate2D(latitude: 35.662, longitude: 139.713)
        let amount = try XCTUnwrap(CompanionPlacePresentation.distanceAmount(to: destination, from: center))
        let label = try XCTUnwrap(CompanionPlacePresentation.beforeFocus(to: destination, from: center))
        XCTAssertTrue(label.hasSuffix(amount))
        XCTAssertNotEqual(label, CompanionPlacePresentation.distance(to: destination, from: center, usesGPS: true))
        XCTAssertNotEqual(label, CompanionPlacePresentation.distance(to: destination, from: center, usesGPS: false))
        XCTAssertNil(CompanionPlacePresentation.beforeFocus(to: nil, from: center))
        XCTAssertNil(CompanionPlacePresentation.beforeFocus(to: destination, from: nil))
    }

    func testOnlyPresentPlaceFactsAreDisplayed() {
        typealias Facts = CompanionPlacePresentation.Facts
        for invalid in [" \n", "javascript:foo()", "file:///local", "about:blank", "https://", "https://user@example.com"] {
            let facts = Facts(address: "\n", hours: " ", priceLevel: 0, website: invalid)
            XCTAssertTrue(facts.isEmpty)
        }
        for price in [0.5, 4.1, Double.nan, Double.infinity] {
            XCTAssertTrue(Facts(address: nil, hours: nil, priceLevel: price, website: nil).isEmpty)
        }
        let facts = Facts(address: " A St. \n", hours: "\nMon 8–9", priceLevel: 2.5, website: " https://example.org/ ")
        XCTAssertFalse(facts.isEmpty)
        XCTAssertEqual(facts.address, "A St.")
        XCTAssertEqual(facts.hours, "Mon 8–9")
        XCTAssertEqual(facts.priceLevel, 2.5)
        XCTAssertEqual(facts.website?.host, "example.org")
    }

    func testSourceLabelsRetainProvenanceWithoutClaimingLiveVerification() {
        let oldRecord = Date(timeIntervalSince1970: 1_577_836_800)
        let user = InformationSource(type: .user, attribution: "Mina & Jun", verifiedAt: oldRecord)
        let chinese = InformationSource(type: .fieldVisit, attribution: "小林的到访笔记", verifiedAt: oldRecord)
        let handle = InformationSource(type: .reddit, attribution: "@MinaTravels", verifiedAt: oldRecord)
        let link = URL(string: "https://archive.example.org/travel/original-note")!
        let linked = InformationSource(type: .blog, url: link, verifiedAt: oldRecord)

        XCTAssertEqual(CompanionPlacePresentation.sourceName(user), "Mina & Jun")
        XCTAssertEqual(CompanionPlacePresentation.sourceName(chinese), "小林的到访笔记")
        XCTAssertEqual(CompanionPlacePresentation.sourceName(handle), "@MinaTravels")
        XCTAssertEqual(CompanionPlacePresentation.sourceName(linked), link.host)
        for source in [user, chinese, handle, linked] {
            let label = CompanionPlacePresentation.sourceName(source).lowercased()
            for unearnedClaim in ["实时", "已核验", "live", "verified"] {
                XCTAssertFalse(label.contains(unearnedClaim), "An old attributed source is not live verification.")
            }
        }
    }

    func testShippingSeedSummariesHaveChineseDisplayCoverage() throws {
        // Prefer the host app's shipping resource; the test bundle is a fallback
        // for an unhosted target using the same bundled JSON, never a test fixture.
        let bundles = [Bundle.main, Bundle(for: Self.self)]
        let url = try XCTUnwrap(bundles.lazy.compactMap { bundle in
            bundle.url(forResource: "seed_experiences", withExtension: "json")
                ?? bundle.url(forResource: "seed_experiences", withExtension: "json", subdirectory: "JSON")
        }.first, "The shipping seed_experiences.json must be bundled for this regression.")
        let records = try JSONDecoder.iso8601Decoder.decode([Experience].self, from: Data(contentsOf: url))
        XCTAssertGreaterThanOrEqual(records.count, 34)
        let untranslatedDisclosure = CompanionPlacePresentation.summary("Unknown seed regression probe \(UUID())", chinese: true)
        for record in records {
            let display = CompanionPlacePresentation.summary(record.oneLiner, chinese: true)
            XCTAssertNotEqual(display, untranslatedDisclosure, "Missing reviewed Chinese summary for \(record.id).")
            XCTAssertNotNil(display.range(of: #"\p{Han}"#, options: .regularExpression),
                            "The Chinese place surface must show Chinese summary copy for \(record.id).")
            XCTAssertEqual(CompanionPlacePresentation.summary(record.oneLiner, chinese: false), record.oneLiner)
        }
    }
}

final class CompanionMapRefinementTests: XCTestCase {
    func testCitySearchAcceptsCopiedNamesAndCodes() {
        for query in ["", "  \n", " cMi ", "\nChiang Mai ", "mai"] {
            XCTAssertTrue(CompanionPlacePresentation.matchesCity(query: query, name: "Chiang Mai", code: "cmi"))
        }
        XCTAssertTrue(CompanionPlacePresentation.matchesCity(query: "SaO", name: "São Paulo", code: "gru"))
        XCTAssertFalse(CompanionPlacePresentation.matchesCity(query: "Lisbon", name: "Chiang Mai", code: "cmi"))
    }

    func testLinkBadgesRequireAnOpenableWebSource() throws {
        let date = Date(timeIntervalSince1970: 0)
        for address in ["https://example.org/note", "http://example.org", "HTTPS://example.org/path"] {
            let url = try XCTUnwrap(URL(string: address))
            let source = InformationSource(type: .blog, url: url, verifiedAt: date)
            XCTAssertEqual(CompanionPlacePresentation.sourceURL(source), url)
        }
        for address in ["file:///note", "solocompass://route", "/relative", "https:missing-host"] {
            let url = try XCTUnwrap(URL(string: address))
            let source = InformationSource(type: .blog, url: url, verifiedAt: date)
            XCTAssertNil(CompanionPlacePresentation.sourceURL(source))
        }
        XCTAssertNil(CompanionPlacePresentation.sourceURL(.init(type: .fieldVisit, verifiedAt: date)))
    }

    func testEvaluationFixturesAreSampleNotCuratedOrVerified() {
        let now = Date()
        func experience(sources: [InformationSource], reason: String) -> Experience {
            Experience(
                id: "exp_fixture_check",
                title: "Fixture",
                oneLiner: "one",
                whyItMatters: "why",
                category: .culture,
                location: ExperienceLocation(coordinates: [139.718, 35.662], cityCode: "tyo"),
                bestTimes: [TimeWindow(startHour: 10, endHour: 22)],
                durationMinutes: .init(min: 30, max: 60),
                howTo: [],
                realInconveniences: [],
                soloScore: SoloScore(
                    overall: 7,
                    breakdown: .init(
                        seatingFriendly: 7, soloPatronRatio: 7, staffPressure: 7,
                        soloPortioning: 7, ambianceFit: 7, safety: 7
                    ),
                    basedOnCount: 1
                ),
                sources: sources,
                confidence: Confidence(
                    level: 4,
                    lastVerifiedAt: now,
                    reason: reason,
                    signals: .init(
                        aiScrapeAgeDays: 0, passiveGpsHits30d: 0,
                        activeReports30d: 0, trustedVerifications: 0
                    )
                ),
                nearbyExperienceIds: [],
                stats: .init(completionCount: 0, averageRating: 0),
                status: .active,
                createdAt: now,
                updatedAt: now
            )
        }
        let fixture = experience(
            sources: [InformationSource(type: .user, attribution: "curator: rubric fixture", verifiedAt: now)],
            reason: "Verified by 2 trusted reporters, 3 active reports in last 30d"
        )
        XCTAssertTrue(fixture.isEvaluationFixture)
        XCTAssertEqual(fixture.trustBadgeLevel, .sample)
        XCTAssertEqual(CompanionPlacePresentation.sourceLabel(for: fixture), TrustBadge.Level.sample.label)
        let fixtureSourceName = CompanionPlacePresentation.sourceName(
            InformationSource(type: .user, attribution: "curator: rubric fixture", verifiedAt: now))
        XCTAssertNotEqual(fixtureSourceName, "curator: rubric fixture")
        XCTAssertFalse(fixtureSourceName.lowercased().contains("rubric"))
        XCTAssertEqual(
            fixtureSourceName,
            companionMapText("companion.source.sample", "示例来源（评估样例）"),
            "Fixture sources must resolve to the localized sample label")

        let curated = experience(
            sources: [InformationSource(type: .wikivoyage, attribution: "Wikivoyage", verifiedAt: now)],
            reason: "Checked against the guide"
        )
        XCTAssertFalse(curated.isEvaluationFixture)
        XCTAssertEqual(curated.trustBadgeLevel, .curated)
    }

    func testBuiltInCautionsCarryReviewedChineseOnlyForVettedCopy() {
        let unknown = "An unseen caution with no reviewed translation 912"
        XCTAssertNil(CompanionPlacePresentation.cautionTranslations[unknown])
        XCTAssertNotNil(CompanionPlacePresentation.cautionTranslations["Café closes 21:30, store closes 22:00"])
        XCTAssertFalse(CompanionPlacePresentation.cautionTranslations.isEmpty)
        for (source, translation) in CompanionPlacePresentation.cautionTranslations {
            XCTAssertTrue(CompanionPlacePresentation.isChinese(translation), "Missing Chinese for: \(source)")
            XCTAssertFalse(CompanionPlacePresentation.isChinese(source), "Source copy should stay English: \(source)")
        }
    }

    func testPlaceTimeZoneResolvesCatalogCitiesAndLeavesUnknownToDeviceClock() {
        XCTAssertEqual(CompanionPlacePresentation.placeTimeZone(cityCode: "tyo")?.identifier, "Asia/Tokyo")
        XCTAssertEqual(CompanionPlacePresentation.placeTimeZone(cityCode: "TOKYO")?.identifier, "Asia/Tokyo")
        XCTAssertEqual(CompanionPlacePresentation.placeTimeZone(cityCode: "nyc")?.identifier, "America/New_York")
        XCTAssertNil(CompanionPlacePresentation.placeTimeZone(cityCode: "custom_123"))
        XCTAssertNil(CompanionPlacePresentation.placeTimeZone(cityCode: ""))
    }

    func testNowJudgmentReadsDestinationClockAndNamesOutsideWindows() throws {
        let iso = ISO8601DateFormatter()
        func experience(cityCode: String, windows: [TimeWindow]) -> Experience {
            let now = Date()
            return Experience(
                id: "exp_now_judgment",
                title: "T",
                oneLiner: "one",
                whyItMatters: "why",
                category: .culture,
                location: ExperienceLocation(coordinates: [139.718, 35.662], cityCode: cityCode),
                bestTimes: windows,
                durationMinutes: .init(min: 30, max: 60),
                howTo: [],
                realInconveniences: [],
                soloScore: SoloScore(
                    overall: 7,
                    breakdown: .init(
                        seatingFriendly: 7, soloPatronRatio: 7, staffPressure: 7,
                        soloPortioning: 7, ambianceFit: 7, safety: 7
                    ),
                    basedOnCount: 1
                ),
                sources: [],
                confidence: Confidence(
                    level: 1, lastVerifiedAt: now, reason: "test",
                    signals: .init(aiScrapeAgeDays: 0, passiveGpsHits30d: 0, activeReports30d: 0, trustedVerifications: 0)
                ),
                nearbyExperienceIds: [],
                stats: .init(completionCount: 0, averageRating: 0),
                status: .active,
                createdAt: now,
                updatedAt: now
            )
        }
        let tokyo = experience(cityCode: "tyo", windows: [TimeWindow(startHour: 10, endHour: 22)])
        // 04:30 UTC = 13:30 in Tokyo → inside.
        let inside = try XCTUnwrap(CompanionPlacePresentation.nowJudgment(
            for: tokyo, at: try XCTUnwrap(iso.date(from: "2027-01-04T04:30:00Z"))))
        XCTAssertEqual(inside.kind, .inside)
        XCTAssertEqual(inside.clock, "13:30")
        XCTAssertTrue(inside.usesDestinationClock)
        // 00:30 UTC = 09:30 in Tokyo → the window opens later today.
        let later = try XCTUnwrap(CompanionPlacePresentation.nowJudgment(
            for: tokyo, at: try XCTUnwrap(iso.date(from: "2027-01-04T00:30:00Z"))))
        XCTAssertEqual(later.kind, .later(window: "10:00–22:00"))
        XCTAssertEqual(later.clock, "09:30")
        // 13:30 UTC = 22:30 in Tokyo → today's window already closed.
        let closed = try XCTUnwrap(CompanionPlacePresentation.nowJudgment(
            for: tokyo, at: try XCTUnwrap(iso.date(from: "2027-01-04T13:30:00Z"))))
        XCTAssertEqual(closed.kind, .nextApplicable(window: "10:00–22:00", dayOffset: 1))
        XCTAssertEqual(closed.clock, "22:30")
        // Monday-only window seen on a Tuesday (2027-01-05 04:30 UTC = Tuesday 13:30 Tokyo):
        // report the next actually applicable day, not "today".
        let mondayOnly = experience(cityCode: "tyo", windows: [TimeWindow(startHour: 10, endHour: 22, dayOfWeek: [1])])
        let offDay = try XCTUnwrap(CompanionPlacePresentation.nowJudgment(
            for: mondayOnly, at: try XCTUnwrap(iso.date(from: "2027-01-05T04:30:00Z"))))
        XCTAssertEqual(offDay.kind, .nextApplicable(window: "10:00–22:00", dayOffset: 6))
        // Monday 18:00 Tokyo: Monday 10–11 has passed, so the next applicable
        // slot is Tuesday 08–09 — not today's earlier window.
        let mixedDays = experience(cityCode: "tyo", windows: [
            TimeWindow(startHour: 10, endHour: 11, dayOfWeek: [1]),
            TimeWindow(startHour: 8, endHour: 9, dayOfWeek: [2]),
        ])
        let mondayEvening = try XCTUnwrap(CompanionPlacePresentation.nowJudgment(
            for: mixedDays, at: try XCTUnwrap(iso.date(from: "2027-01-04T09:00:00Z"))))
        XCTAssertEqual(mondayEvening.kind, .nextApplicable(window: "08:00–09:00", dayOffset: 1))
        XCTAssertEqual(mondayEvening.clock, "18:00")
        let mondayMorning = try XCTUnwrap(CompanionPlacePresentation.nowJudgment(
            for: mixedDays, at: try XCTUnwrap(iso.date(from: "2027-01-04T01:30:00Z"))))
        XCTAssertEqual(mondayMorning.kind, .inside)
        // Legacy seed rows record after-midnight ranges as hours 24–26; they
        // must match 00:00–02:00 and never render "26:00".
        let legacy = experience(cityCode: "tyo", windows: [TimeWindow(startHour: 24, endHour: 26)])
        let night = try XCTUnwrap(CompanionPlacePresentation.nowJudgment(
            for: legacy, at: try XCTUnwrap(iso.date(from: "2027-01-03T16:00:00Z"))))
        XCTAssertEqual(night.kind, .inside)
        XCTAssertEqual(night.clock, "01:00")
        XCTAssertEqual(
            CompanionPlacePresentation.windowRange(TimeWindow(startHour: 24, endHour: 26)), "00:00–02:00")
        // Unknown city falls back to the device clock and says so.
        let unknown = experience(cityCode: "custom_1", windows: [TimeWindow(startHour: 0, endHour: 23)])
        let device = try XCTUnwrap(CompanionPlacePresentation.nowJudgment(for: unknown, at: Date()))
        XCTAssertFalse(device.usesDestinationClock)
    }

    func testBuiltInTimeNotesCarryReviewedChineseAndNeverInventFacts() {
        XCTAssertFalse(CompanionPlacePresentation.timeNoteTranslations.isEmpty)
        XCTAssertNotNil(
            CompanionPlacePresentation.timeNoteTranslations["Weekday 10:00-13:00 and 15:00-18:00 near-empty single tables"])
        XCTAssertNil(CompanionPlacePresentation.timeNoteTranslations["An unseen time note 404"])
        for (source, translation) in CompanionPlacePresentation.timeNoteTranslations {
            XCTAssertTrue(CompanionPlacePresentation.isChinese(translation), "Missing Chinese for: \(source)")
            XCTAssertFalse(CompanionPlacePresentation.isChinese(source), "Source note should stay English: \(source)")
        }
    }
}
