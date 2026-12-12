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
    var loadedFilter: FootprintFilter?
    var loadFailed = false
    var loadingPhotos = false
    var retry = 0
    var day = FootprintMapDay()
    var places: [FootprintReview.Place] = []
    var camera: MapCameraPosition = .automatic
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
        loadingPhotos = false
        loadedFilter = nil
        showsJournal = false
        showsFilters = false
    }

    private mutating func resetSelection() {
        epoch &+= 1
        selection = nil
        day = FootprintMapDay()
        places = []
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
