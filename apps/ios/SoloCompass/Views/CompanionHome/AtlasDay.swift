import MapKit

/// A single, consistent read of the local day. Never writes the track or its bounds to the tile cache.
struct AtlasDay: Sendable {
    let revisionID = UUID()
    let map: FootprintMapDay
    let story: FootprintDayStory
    let memory: AtlasMemory
    let bounds: MKMapRect?
    let ids: Set<UUID>
    let photoCount: Int
    let overview: FootprintMapDay.Drawing

    init(_ map: FootprintMapDay, story: FootprintDayStory? = nil, period: AtlasPeriod = .day,
         calendar: Calendar = .current, interval: DateInterval? = nil) {
        memory = AtlasMemory(map, period: period, calendar: calendar, interval: interval)
        self.story = story ?? FootprintDayStory()
        self.map = map
        ids = Set(map.entries.map(\.id))
        // The journal's detail renderer limits visible segments. The overview
        // instead retains both ends of every segment and never bridges gaps.
        let pointBudget = max(2, min(512, 16_384 / max(1, map.routes.count)))
        let trails: [FootprintMapDay.Drawing.Trail] = map.routes.enumerated().map { index, route in
            FootprintTrailGeometry.trail(id: index, in: map, range: 0...(route.count - 1),
                                         limit: pointBudget, sections: story?.sections[index] ?? [])
        }
        overview = .init(
            trails: trails, isolatedPoints: Array((story?.isolated ?? map.isolatedPoints).suffix(192)),
            stops: map.stops, photos: Array(map.photos.suffix(96)), endpoint: map.routeEndpoint)
        photoCount = map.rows.lazy.filter { $0.kind == .photo }.count
        switch map.cameraFrame(focusRecent: false) {
        case .rect(let rect):
            bounds = rect
        case .region(let region):
            // Keep the antimeridian on the inside of the frame.
            let center = MKMapPoint(region.center)
            let width = MKMapSize.world.width * region.span.longitudeDelta / 360
            let north = MKMapPoint(
                .init(latitude: region.center.latitude + region.span.latitudeDelta / 2, longitude: 0))
            let south = MKMapPoint(
                .init(latitude: region.center.latitude - region.span.latitudeDelta / 2, longitude: 0))
            bounds = MKMapRect(x: center.x - width / 2, y: north.y, width: width, height: south.y - north.y)
        case nil: bounds = nil
        }
    }

    /// Account for controls in points, and center the requested scale in the uncovered part of the screen.
    func viewport(size: CGSize, top: CGFloat, bottom: CGFloat,
                  scale: AtlasMapScale = .footprint,
                  streetCoordinate: CLLocationCoordinate2D? = nil) -> FootprintPostcardViewport {
        guard let bounds, size.width > 0, size.height > 0,
            bounds.midX.isFinite, bounds.midY.isFinite
        else { return AtlasRequest.sample }
        let offset = min(max((bottom - top) * 0.5, -size.height * 0.18), size.height * 0.18)
        if scale == .street {
            let center = streetCoordinate.map(MKMapPoint.init)
                ?? MKMapPoint(x: bounds.midX, y: bounds.midY)
            let latitude = min(85, max(-85, center.coordinate.latitude))
            let span = min(MKMapSize.world.width, 520 * MKMapPointsPerMeterAtLatitude(latitude))
            return .init(center: MKMapPoint(x: center.x, y: center.y + offset * span / size.width), span: span)
        }
        let latitude = min(85, max(-85, MKMapPoint(x: bounds.midX, y: bounds.midY).coordinate.latitude))
        let perMeter = MKMapPointsPerMeterAtLatitude(latitude)
        let minimumMeters: Double = scale == .city ? 8_000 : 1_200
        let minimumSpan = minimumMeters * perMeter
        let height = max(size.height * 0.35, size.height - top - bottom)
        let fit = max(bounds.width, bounds.height * size.width / height)
        let fitted = scale == .city ? fit * 1.12 : fit
        let span = min(MKMapSize.world.width, max(minimumSpan, fitted))
        return .init(center: MKMapPoint(x: bounds.midX, y: bounds.midY + offset * span / size.width), span: span)
    }
}

/// Kept by the journal view, not a singleton. A different account/access generation gets a fresh window.
struct AtlasWindow {
    private(set) var pages: [Date: AtlasDay] = [:]
    private(set) var revision: Int?
    private(set) var latest: Date?
    private(set) var hasLatest = false

    mutating func setLatest(_ date: Date?) {
        latest = date
        hasLatest = true
    }

    mutating func insert(_ page: AtlasDay, on day: Date, selected: Date, calendar: Calendar) {
        pages[day] = page
        pages = pages.filter { abs(calendar.dateComponents([.day], from: selected, to: $0.key).day ?? 9) <= 1 }
    }

    static func neighbors(of date: Date, through today: Date, calendar: Calendar) -> [Date] {
        [-1, 1].compactMap { calendar.date(byAdding: .day, value: $0, to: date) }.filter { $0 <= today }
    }

    static func canKeepFrame(_ page: AtlasDay, after changes: FootprintHistoryChanges.Delta?) -> Bool {
        guard let changes else { return false }
        return page.ids.isDisjoint(with: changes.ids)
    }

    mutating func advance(to newRevision: Int, changes: FootprintHistoryChanges.Delta?, calendar: Calendar) {
        guard revision != newRevision else { return }
        revision = newRevision
        hasLatest = false
        guard let changes else {
            pages.removeAll()
            return
        }
        let dates = Set(
            changes.timestamps.map {
                calendar.startOfDay(for: Date(timeIntervalSince1970: Double($0) / 1000))
            })
        pages = pages.filter { date, page in
            let start = FootprintEntry.timestamp(date)
            return !dates.contains(date) && page.ids.isDisjoint(with: changes.ids)
                && !changes.visits.contains(where: { $0.contains(start) })
        }
    }
}
