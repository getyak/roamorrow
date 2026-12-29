import MapKit
import SwiftUI

struct FootprintMapState {
    var showsJournal = false
    var isActive = false
    var filter = FootprintFilter()
    var history = FootprintHistory()
    var days: [FootprintHistory.Day] = []
    var visibleCities: [FootprintCity] = []
    var historyRevision: Int?
    var snapshot: FootprintJournalSnapshot?
    var loadedDay: Date?
    var projectedQuery: FootprintDrawingQuery?

    func canReuse(revision: Int, snapshot: FootprintJournalSnapshot?, today: Date, calendar: Calendar) -> Bool {
        snapshot != nil && self.snapshot == snapshot && historyRevision == revision && !loadFailed &&
            loadedFilter == filter && loadedDay == today && history.calendar == calendar
    }

    var loadedFilter: FootprintFilter?
    var loadFailed = false
    var loadingPhotos = false
    var retry = 0
    var day = FootprintMapDay()
    var places: [FootprintReview.Place] = []
    var relatedPhotos = FootprintReview.PhotoIndex()
    var camera: MapCameraPosition = .automatic
    // The binding's positionedByUser value belongs to the old Map instance.
    // Keep the settled MapKit camera separate from canonical drawing bounds.
    var settledCamera: MapCamera?
    var drawingBounds = MKMapRect.world
    var drawing = ProjectedFootprintDrawing.empty
    var routePreview: FootprintRoutePreviewData?
    var presentedRoutePreview: FootprintRoutePreviewData?
    var centeredOnRequest = false
    var userMovedCamera = false
    var fitFrame: FootprintMapDay.CameraFrame?
    var recentFrame: FootprintMapDay.CameraFrame?
    var drawingRevision = 0
    var needsRecenter = false
    var selection: UUID?
    var showsFilters = false

    private(set) var epoch = 0

    @MainActor
    func restoreCamera(on presentation: MapCoordinatePresentation) {
        guard let settledCamera else { return }
        presentation.position = .camera(settledCamera)
    }

    mutating func setFilter(_ value: FootprintFilter) -> Bool {
        guard filter != value else { return false }
        filter = value
        resetSelection()
        return true
    }

    mutating func clearHistory() {
        resetSelection()
        filter = FootprintFilter()
        history = FootprintHistory()
        drawingBounds = .world
        historyRevision = nil
        snapshot = nil
        camera = .automatic
        loadingPhotos = false
        loadedFilter = nil
        showsJournal = false
        showsFilters = false
    }

    private mutating func resetSelection() {
        epoch &+= 1
        loadedFilter = nil
        loadedDay = nil
        projectedQuery = nil
        settledCamera = nil
        selection = nil
        day = FootprintMapDay()
        places = []
        relatedPhotos = .init()
        drawing = .empty
        routePreview = nil
        presentedRoutePreview = nil
        centeredOnRequest = false
        userMovedCamera = false
        fitFrame = nil
        recentFrame = nil
        drawingRevision &+= 1
        days = []
        visibleCities = []
        needsRecenter = false
        loadFailed = false
    }
}

struct FootprintDrawingQuery: Equatable, Sendable {
    let revision: Int
    let calibration: UInt
    let bounds: MKMapRect

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.calibration == rhs.calibration &&
            lhs.bounds.minX == rhs.bounds.minX &&
            lhs.bounds.minY == rhs.bounds.minY && lhs.bounds.width == rhs.bounds.width && lhs.bounds.height == rhs.bounds.height
    }
}
