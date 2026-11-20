import MapKit
import SwiftUI
#if DEBUG
import OSLog
#endif

/// Map, camera and browsing state stay mounted across the four primary tabs.
@MainActor
struct CompanionNearbyView: View {
    @Binding var sheet: CompanionHomePresentation?
    let store: CompanionHomeStore
    let routeSession: CompanionRouteSession
    var isActive = true
    var onModelReady: ((MapViewModel) -> Void)? = nil
    var onConversation: () -> Void
    var onReturnToSource: () -> Void = {}
    var onAskPlace: (Experience) -> Void = { _ in }
    var onAskArea: (CompanionHomeAreaScope) -> Void = { _ in }
    var messageRevealToken = 0
    @Environment(LocationService.self) private var location
    @Environment(ExperienceService.self) private var experiences
    @Environment(AIService.self) private var ai
    @Environment(UserPreferences.self) private var preferences
    @State private var model: MapViewModel?

    var body: some View {
        Group {
            if let model {
                CompanionNearbyMap(sheet: $sheet, store: store, routeSession: routeSession,
                    isActive: isActive, location: location, model: model,
                    onModelReady: onModelReady, onConversation: onConversation,
                    onReturnToSource: onReturnToSource, onAskPlace: onAskPlace, onAskArea: onAskArea,
                    messageRevealToken: messageRevealToken)
            } else { Color(.systemGroupedBackground) }
        }
        .task {
            guard model == nil else { return }
            model = MapViewModel(locationService: location, experienceService: experiences,
                                 aiService: ai, preferences: preferences)
        }
    }
}

@MainActor
private struct CompanionNearbyMap: View {
    @Binding var sheet: CompanionHomePresentation?
    let store: CompanionHomeStore
    let routeSession: CompanionRouteSession
    let isActive: Bool
    let location: LocationService
    @Bindable var model: MapViewModel
    var onModelReady: ((MapViewModel) -> Void)?
    var onConversation: () -> Void
    var onReturnToSource: () -> Void = {}
    var onAskPlace: (Experience) -> Void = { _ in }
    var onAskArea: (CompanionHomeAreaScope) -> Void = { _ in }
    var messageRevealToken = 0
    @State private var didReportModel = false
    @State private var hasActivatedMap = false
    @State private var consumedMessageRevealToken = 0
    @State private var viewport = MapInteractionCoordinator()
    @State private var locationRequested = false
    @State private var mapCenter: CLLocationCoordinate2D?
    @State private var lastCamera: MapCamera?
    @State private var currentRegion: MKCoordinateRegion?
    @State private var searchQuery = ""
    @State private var showsSearch = false
    @State private var searchTask: Task<Void, Never>?
    @State private var showFootprints = false
    @State private var footprintsActive = false
    @State private var footprintFilter = FootprintFilter()
    @State private var footprintHistory = FootprintHistory()
    @State private var footprintDays: [FootprintHistory.Day] = []
    @State private var footprintVisibleCities: [FootprintCity] = []
    @State private var footprintHistoryRevision: Int?
    @State private var loadedFootprintFilter: FootprintFilter?
    @State private var footprintLoadFailed = false
    @State private var footprintRetry = 0
    @State private var footprintDay = FootprintMapDay()
    @State private var footprintCamera: MapCameraPosition = .automatic
    @State private var lastFootprintCamera: MapCamera?
    @State private var footprintNeedsRecenter = false
    @State private var footprintSelection: UUID?
    @State private var showFootprintFilters = false
    @State private var footprintRecorder = FootprintRecorder.shared
    @State private var workspaceHeaderHeight: CGFloat = 160
    @State private var mapControlsHeight: CGFloat = 44
    @State private var selectedPlaceID: String?
    @State private var level: CompanionPanelLevel = .collapsed
    @State private var page: PanelPage = .browse
    @State private var controlsVisible = true
    @State private var keyboardVisible = false
    @State private var filterOptions = false
    @State private var endingRoute = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(UserPreferences.self) private var preferences
    @Environment(ExperienceService.self) private var experiences

    private enum PanelPage { case browse, place, route }
    private var place: Experience? {
        selectedPlaceID.flatMap { id in model.allExperiences.first { $0.id == id } ?? experiences.getExperience(id: id) }
    }
    private var panelHeight: CGFloat {
        if keyboardVisible { return 290 }
        switch page {
        case .browse: return 370
        case .place: return 290
        case .route: return 335
        }
    }

    private var showsMapChrome: Bool {
        controlsVisible || voiceOver || typeSize.isAccessibilitySize || keyboardVisible
    }

    @ViewBuilder private var mapSurface: some View {
        if footprintsActive { footprintMap } else { map }
    }

    var body: some View {
        mapLifecycle
            .onChange(of: location.currentLocation) { _, value in
                guard isActive, scenePhase == .active, locationRequested, let value else { return }
                model.followUserLocation(value.coordinate)
            }
            .onChange(of: model.selectedCity) { _, _ in
                searchTask?.cancel()
                if locationRequested { location.stopUpdating() }
                locationRequested = false
                mapCenter = model.cameraPosition.region?.center
                selectedPlaceID = nil
                page = .browse
            }
            .onChange(of: model.mapBrowseMode) { _, _ in
                searchTask?.cancel()
            }
            .onChange(of: preferences.favoritedExperiences) { _, _ in
                model.refreshFavorites()
            }
            .onChange(of: messageRevealToken) { _, _ in
                consumeMessageReveal()
            }
            .onChange(of: model.selectedExperience?.id) { _, id in
                selectedPlaceID = id
                page = id == nil ? .browse : .place
                if id != nil && isActive { expand() }
            }
            .onChange(of: model.messageResultIDs) { _, ids in
                if ids != nil {
                    selectedPlaceID = model.selectedExperience?.id
                    page = selectedPlaceID == nil ? .browse : .place
                    if isActive { expand() }
                }
            }
            .onChange(of: model.visibleExperiences.map(\.id)) { _, ids in
                if let selectedPlaceID, !ids.contains(selectedPlaceID) {
                    self.selectedPlaceID = nil; page = .browse
                }
            }
            .onChange(of: experiences.allExperiences.map(\.id)) { _, _ in
                if let center = distanceOrigin { model.refreshForLocation(center) }
            }
            .onChange(of: routeSession.revealRequest) { _, _ in
                consumeRouteReveal()
            }
            .onChange(of: routeSession.active?.contextID) { _, value in
                if value == nil && page == .route { page = .browse; collapse() }
                else { consumeRouteReveal() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                guard isActive else { return }
                keyboardVisible = true
                if showsSearch { level = .collapsed } else { expand() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardVisible = false }
    }

    private var mapWorkspace: some View {
        Group {
        if hasActivatedMap || isActive {
        mapSurface
            .ignoresSafeArea(edges: [.top, .bottom])
            .overlay { GeometryReader { proxy in
                VStack(spacing: 8) {
                    Group {
                        if footprintsActive { footprintToolbar } else { workspaceHeader }
                    }
                        .opacity(showsMapChrome ? 1 : 0)
                        .allowsHitTesting(showsMapChrome)
                        .accessibilityHidden(!showsMapChrome)
                        .background { GeometryReader { geometry in
                            Color.clear.preference(key: CompanionMapHeaderHeight.self, value: geometry.size.height)
                        } }
                    Spacer(minLength: 0)
                    if footprintsActive {
                        footprintPanel
                            .opacity(showsMapChrome ? 1 : 0)
                            .allowsHitTesting(showsMapChrome)
                            .accessibilityHidden(!showsMapChrome)
                    } else if !keyboardVisible {
                    mapControls
                        .background { GeometryReader { geometry in
                            Color.clear.preference(key: CompanionMapControlsHeight.self, value: geometry.size.height)
                        } }
                        .opacity(showsMapChrome ? 1 : 0)
                        .allowsHitTesting(showsMapChrome)
                        .accessibilityHidden(!showsMapChrome)
                    CompanionMapPanel(level: $level, expandedHeight: panelHeight,
                                      availableHeight: max(86, proxy.size.height - workspaceHeaderHeight - mapControlsHeight - 24)) {
                        collapsedSummary
                    } header: {
                        panelHeader
                    } content: {
                        panelContent
                    }
                    .opacity(showsMapChrome || page == .route ? 1 : 0)
                    .allowsHitTesting(showsMapChrome || page == .route)
                    .accessibilityHidden(!showsMapChrome && page != .route)
                    }
                }
                .onPreferenceChange(CompanionMapHeaderHeight.self) { workspaceHeaderHeight = $0 }
                .onPreferenceChange(CompanionMapControlsHeight.self) { mapControlsHeight = $0 }
                .padding(.horizontal, 12).padding(.bottom, 8)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .opacity(sheet == nil ? 1 : 0)
                .allowsHitTesting(sheet == nil)
                .accessibilityHidden(sheet != nil)
            } }
        } else { Color.clear }
        }
    }

    private var mapLifecycle: some View {
        mapWorkspace
            .task {
                if isActive { hasActivatedMap = true }
                if !didReportModel {
                    didReportModel = true
                    onModelReady?(model)
                    if routeSession.active != nil { page = .route }
                }
                consumeRouteReveal()
                consumeMessageReveal()
            }
            .onChange(of: isActive) { _, active in
                if !active {
                    if model.cameraPosition.positionedByUser, let lastCamera {
                        model.cameraPosition = .camera(lastCamera)
                    }
                    #if DEBUG
                    traceGlobalResign("inactive", phase: "before")
                    #endif
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    #if DEBUG
                    traceGlobalResign("inactive", phase: "after")
                    #endif
                    controlsVisible = true
                    if sheet?.isMapTask == true { sheet = nil }
                    if locationRequested { location.stopUpdating() }
                } else {
                    hasActivatedMap = true
                    consumeRouteReveal()
                    consumeMessageReveal()
                    if locationRequested && scenePhase == .active { location.startUpdating() }
                }
            }
            .onChange(of: scenePhase) { _, phase in
                guard locationRequested else { return }
                if phase == .active && isActive { location.startUpdating() } else { location.stopUpdating() }
            }
            .sheet(isPresented: $showFootprints) { footprintJournal }
            .sheet(isPresented: $showFootprintFilters) {
                FootprintFilterSheet(history: footprintHistory, filter: footprintFilter, apply: setFootprintFilter)
            }
            .task(id: footprintQuery) {
                if let query = footprintQuery { await loadFootprints(query) }
            }
            .onChange(of: footprintRecorder.historyScope) { _, _ in clearFootprintHistory() }
            .onDisappear { searchTask?.cancel(); if locationRequested { location.stopUpdating() } }
    }

    private var map: some View {
        Map(position: $model.cameraPosition) {
            ForEach(Array(model.clusteredMapItems.prefix(50))) { item in
                if let coordinate = item.coordinate {
                    Annotation(annotationTitle(item), coordinate: coordinate) {
                        Button { select(item) } label: {
                            marker(item).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(annotationTitle(item))
                        .accessibilityIdentifier(annotationID(item))
                    }
                }
            }
            if locationRequested && isActive { UserAnnotation() }
        }
        .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
        .accessibilityIdentifier("companion.nearby.map")
        .onMapCameraChange(frequency: .continuous) { context in
            guard isActive, !footprintsActive else { return }
            let changed = lastCamera != context.camera
            lastCamera = context.camera
            // positionedByUser describes the last camera owner. A duplicate
            // MapKit callback while opening controls is not a new gesture.
            guard changed else { return }
            if model.cameraPosition.positionedByUser { searchTask?.cancel() }
            if model.cameraPosition.positionedByUser { hideMapChrome() }
        }
        .onMapCameraChange(frequency: .onEnd) { context in
            guard isActive, !footprintsActive else { return }
            revealMapChrome()
            mapCenter = context.region.center
            currentRegion = context.region
            let userInteraction = model.cameraPosition.positionedByUser
            if userInteraction || viewport.consumeRefresh(for: context.region) {
                model.settleWorkspaceViewport(context.region, userInteraction: userInteraction)
            } else {
                model.noteWorkspaceViewport(context.region, userInteraction: false)
            }
        }
    }

    private var workspaceHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                if keyboardVisible {
                    cityButton.companionGlass(in: Capsule())
                } else {
                    MapWorkspaceControls(viewModel: model, context: cityButton,
                        sourceLabel: store.mapSource == nil ? nil : companionText("companion.map.sourceKept", "原对话与草稿已保留"),
                        onReturnToConversation: store.mapSource == nil ? nil : onReturnToSource,
                        onOpenFootprints: openFootprintsOnMap)
                }
                Spacer(minLength: 0)
                searchButton
            }
            if showsSearch {
                HStack {
                    TextField(companionText("companion.map.searchPlaceholder", "地点、咖啡馆、书店…"), text: $searchQuery)
                        .font(.body).submitLabel(.search).onSubmit(performSearch)
                        .accessibilityIdentifier("companion.map.searchField")
                    if model.isSearchingWeb { ProgressView() }
                    else {
                        Button(action: performSearch) {
                            Image(systemName: "arrow.up.right").frame(width: 44, height: 44)
                        }.disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityLabel(companionText("companion.map.search", "搜索地点"))
                    }
                }.padding(.leading, 14).companionGlass(in: Capsule())
            }
        }.padding(.top, 8)
    }

    private var searchButton: some View {
        Button {
            showsSearch.toggle()
            if !showsSearch {
                #if DEBUG
                traceGlobalResign("search-toggle-close", phase: "before")
                #endif
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                #if DEBUG
                traceGlobalResign("search-toggle-close", phase: "after")
                #endif
            }
        } label: {
            Image(systemName: "magnifyingglass").font(.system(size: 20))
                .frame(width: 44, height: 44).companionGlass(in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(companionText("companion.map.search", "搜索地点"))
        .accessibilityIdentifier("companion.map.search")
    }

    private var footprintMap: some View {
        Map(position: $footprintCamera) {
            FootprintMapContent(day: footprintDay, selectedID: footprintSelection,
                                title: { FootprintText.title($0, experiences: experiences) },
                                selectionHint: "showOnMap") { id in
                footprintSelection = footprintSelection == id ? nil : id
            }

        }
        .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
        .accessibilityIdentifier("companion.map.footprintLayer")
        .onMapCameraChange(frequency: .continuous) { context in
            guard isActive, footprintsActive, lastFootprintCamera != context.camera else { return }
            lastFootprintCamera = context.camera
            if footprintCamera.positionedByUser {
                footprintNeedsRecenter = footprintDay.hasMap
                hideMapChrome()
            }
        }
        .onMapCameraChange(frequency: .onEnd) { _ in
            if isActive && footprintsActive { revealMapChrome() }
        }
    }

    private var footprintToolbar: some View {
        HStack(spacing: 0) {
            Button {
                footprintsActive = false
                revealMapChrome()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.backward").font(.caption.weight(.semibold))
                    Text(companionText("companion.tab.map", "地图"))
                        .font(.subheadline)
                        .lineLimit(1)
                }
                .padding(.leading, 12)
                .padding(.trailing, 10)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(FootprintText.text("backToMap"))
            .accessibilityIdentifier("companion.map.footprints.back")

            Divider().frame(height: 14).accessibilityHidden(true)
            Button { showFootprintFilters = true } label: {
                HStack(spacing: 7) {
                    Image(systemName: "line.3.horizontal.decrease").font(.footnote.weight(.medium))
                    Text(footprintHistory.title(for: footprintFilter))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.76)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(footprintFilter.isActive ? FootprintStyle.accent : CompanionHomeStyle.ink)
            .accessibilityLabel(FootprintText.text("filterTitle"))
            .accessibilityValue(footprintHistory.title(for: footprintFilter))
            .accessibilityIdentifier("companion.map.footprints.filter")

            if footprintFilter.isActive {
                Button { setFootprintFilter(FootprintFilter()) } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(FootprintText.text("filterReset"))
                .accessibilityIdentifier("companion.map.footprints.reset")
            }
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .companionGlass(in: Capsule(), interactive: false)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
    }

    private var footprintPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            if footprintVisibleCities.count > 1 {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(footprintVisibleCities) { city in
                            Button {
                                var filter = footprintFilter
                                filter.cityID = city.id
                                setFootprintFilter(filter)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "mappin").font(.caption2.weight(.semibold))
                                    Text(city.name).font(.footnote.weight(.semibold))
                                }
                                .padding(.horizontal, 12)
                                .frame(height: 32)
                                .foregroundStyle(FootprintStyle.accent)
                                .companionGlass(in: Capsule(), interactive: false)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("companion.map.footprints.city.\(city.id)")
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .frame(height: 44)
            }
            footprintResultActions
        }
    }

    private var footprintResultActions: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button {
                if footprintLoadFailed { footprintRetry += 1 }
                else if footprintFilter.isActive && footprintDays.isEmpty && footprintRecorder.hasStarted { showFootprintFilters = true }
                else { showFootprints = true }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "book.closed")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(FootprintStyle.accent)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        footprintSummary
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(loadedFootprintFilter != footprintFilter && !footprintLoadFailed)
            .companionGlass(in: RoundedRectangle(cornerRadius: 17), interactive: false)
            .accessibilityIdentifier("companion.map.footprints.journal")
            Spacer(minLength: 0)
            if footprintNeedsRecenter {
                Button {
                    footprintSelection = nil
                    if let position = footprintDay.cameraPosition(focusRecent: true) {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { footprintCamera = position }
                    }
                    footprintNeedsRecenter = false
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .companionGlass(in: Circle())
                .accessibilityLabel(FootprintText.text("filterFit"))
                .accessibilityIdentifier("companion.map.footprints.fullDay")
            }
        }
        .foregroundStyle(CompanionHomeStyle.ink)
    }

    @ViewBuilder private var footprintSummary: some View {
        if let selection = footprintDay.rows.first(where: { $0.id == footprintSelection }) {
            Text(FootprintText.title(selection, experiences: experiences))
                .font(.subheadline.weight(.semibold))
            let time = FootprintText.timeLabel(selection)
            let duration = selection.displayedMinutes.map(FootprintText.durationLabel)
            let date = footprintDays.count > 1 ? selection.date.formatted(.dateTime.month(.abbreviated).day()) : nil
            Text([date, time, duration].compactMap { $0 }.joined(separator: " · "))
                .font(.footnote.monospacedDigit())
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
        } else {
            Text(FootprintText.text(footprintLoadFailed ? "filterRetry" : (footprintRecorder.hasStarted ? "mapJournal" : "enable")))
                .font(.subheadline.weight(.semibold))
            Text(footprintSummaryDetail)
                .font(.caption)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
    }

    private var footprintSummaryDetail: String {
        if footprintLoadFailed { return FootprintText.text("storageError") }
        if loadedFootprintFilter != footprintFilter { return FootprintText.text("filterLoading") }
        let visits = footprintDays.reduce(0) { $0 + $1.stops }
        let photos = footprintDays.reduce(0) { $0 + $1.photos }
        let segments = footprintDay.routes.count
        let metrics = [
            footprintDays.count > 1
                ? String.localizedStringWithFormat(FootprintText.text("filterDays"), footprintDays.count) : nil,
            visits > 0 ? String.localizedStringWithFormat(FootprintText.text("visitCount"), visits) : nil,
            photos > 0 ? String.localizedStringWithFormat(FootprintText.text("photoCount"), photos) : nil,
            segments > 0 ? String.localizedStringWithFormat(FootprintText.text("segmentCount"), segments) : nil,
            segments == 0 && !footprintDay.isolatedPoints.isEmpty
                ? String.localizedStringWithFormat(FootprintText.text("pointCount"), footprintDay.isolatedPoints.count) : nil
        ].compactMap { $0 }
        return metrics.isEmpty ? FootprintText.text(footprintFilter.isActive ? "filterNoMatches" : "filterEmpty")
            : metrics.joined(separator: " · ")
    }

    private func openFootprintsOnMap() {
        guard !footprintsActive else { return }
        if model.cameraPosition.positionedByUser, let lastCamera { model.cameraPosition = .camera(lastCamera) }
        searchTask?.cancel()
        revealMapChrome()
        lastFootprintCamera = nil
        footprintCamera = footprintDay.cameraPosition(focusRecent: true) ?? model.cameraPosition
        footprintNeedsRecenter = false
        footprintsActive = true
    }

    private struct FootprintQuery: Equatable {
        let revision: Int
        let scope: String
        let filter: FootprintFilter
        let today: Date
        let retry: Int
    }

    private var footprintQuery: FootprintQuery? {
        guard footprintsActive, isActive else { return nil }
        return FootprintQuery(revision: footprintRecorder.revision, scope: footprintRecorder.historyScope,
                              filter: footprintFilter, today: Calendar.current.startOfDay(for: Date()), retry: footprintRetry)
    }

    private func setFootprintFilter(_ filter: FootprintFilter) {
        guard footprintFilter != filter else { return }
        footprintSelection = nil
        footprintDay = FootprintMapDay()
        footprintDays = []
        footprintVisibleCities = []
        footprintNeedsRecenter = false
        footprintLoadFailed = false
        footprintFilter = filter
    }

    private func clearFootprintHistory() {
        footprintFilter = FootprintFilter()
        footprintHistory = FootprintHistory()
        footprintDays = []
        footprintVisibleCities = []
        footprintDay = FootprintMapDay()
        footprintSelection = nil
        footprintHistoryRevision = nil
        loadedFootprintFilter = nil
        footprintCamera = model.cameraPosition
        footprintNeedsRecenter = false
        showFootprints = false
        showFootprintFilters = false
    }

    private func loadFootprints(_ query: FootprintQuery) async {
        footprintLoadFailed = false
        do {
            let history: FootprintHistory
            if footprintHistoryRevision == query.revision {
                history = footprintHistory
            } else {
                history = try await footprintRecorder.history(cities: footprintCities)
            }
            let task = Task.detached(priority: .userInitiated) { history.select(query.filter) }
            let selection = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled, footprintQuery == query else { return }
            let reframe = loadedFootprintFilter != query.filter || !footprintDay.hasMap
            footprintHistory = history
            footprintHistoryRevision = query.revision
            loadedFootprintFilter = query.filter
            footprintDay = selection.map
            footprintDays = selection.days
            footprintVisibleCities = selection.cities
            if let footprintSelection, !selection.map.rows.contains(where: { $0.id == footprintSelection }) {
                self.footprintSelection = nil
            }
            if reframe {
                footprintNeedsRecenter = false
                footprintCamera = selection.map.cameraPosition(focusRecent: true) ?? model.cameraPosition
            }
        } catch {
            guard !Task.isCancelled, footprintQuery == query else { return }
            footprintLoadFailed = true
        }
    }

    private var footprintCities: [FootprintCity] {
        let available = model.availableCities
        var cities = available.filter { !$0.code.hasPrefix("custom_") }.map {
            FootprintCity(id: $0.code, name: CompanionPlacePresentation.cityName(code: $0.code, fallback: $0.name), center: $0.center)
        }
        for code in MapViewModel.knownCityCenters.keys.sorted() {
            guard let center = MapViewModel.knownCityCenters[code],
                  !cities.contains(where: { MapViewModel.cityCodeMatches($0.id, selected: code) ||
                      ($0.center.latitude == center.latitude && $0.center.longitude == center.longitude) }) else { continue }
            let fallback = code.replacingOccurrences(of: "-", with: " ").capitalized
            let name = CompanionPlacePresentation.cityName(code: code, fallback: fallback)
            cities.append(FootprintCity(id: code, name: name, center: center))
        }
        return cities
    }

    @ViewBuilder private var footprintJournal: some View {
        let selectedDate = footprintDay.rows.first { $0.id == footprintSelection }?.date
        let singleDate = footprintDays.count == 1 ? footprintDays.first?.date : nil
        let constraints: ((Date) -> Set<UUID>)? = footprintFilter.cityID == nil ? nil : { date in
            entries(on: date)
        }
        if footprintRecorder.hasStarted, let date = selectedDate ?? singleDate {
            FootprintJournalView(date: date, selectedID: footprintSelection, fixedDay: true,
                                 allowedEntryIDs: constraints?(date))
        } else if footprintRecorder.hasStarted, !footprintDays.isEmpty {
            FootprintHistoryJournal(days: footprintDays, scope: footprintHistory.title(for: footprintFilter),
                                    allowedEntryIDs: constraints)
        } else {
            FootprintJournalView()
        }
    }

    private func entries(on date: Date) -> Set<UUID> {
        Set(footprintDay.entries.lazy.filter { Calendar.current.isDate($0.date, inSameDayAs: date) }.map(\.id))
    }

    private func performSearch() {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let origin = model.agentSearchOrigin else { return }
        model.searchThisArea()
        #if DEBUG
        traceGlobalResign("search-submit", phase: "before")
        #endif
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #if DEBUG
        traceGlobalResign("search-submit", phase: "after")
        #endif
        let previous = searchTask
        previous?.cancel()
        searchTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await model.webSearchPOIs(query: query, near: origin.coordinate, constrainWorkspaceResults: true)
        }
    }

    private func consumeMessageReveal() {
        guard isActive, messageRevealToken != consumedMessageRevealToken else { return }
        consumedMessageRevealToken = messageRevealToken
        footprintsActive = false
        searchTask?.cancel()
        searchQuery = ""; showsSearch = false
        model.lastWebSearchResult = nil
        selectedPlaceID = model.selectedExperience?.id
        page = selectedPlaceID == nil ? .browse : .place
        expand()
    }

    private func askCurrentArea() {
        guard let origin = model.agentSearchOrigin else { return }
        let area = CompanionHomeSearchArea(
            name: origin.source == "selected_city" ? currentCityName : companionText("companion.map.area", "这片地图"),
            latitude: origin.coordinate.latitude, longitude: origin.coordinate.longitude,
            cityCode: origin.source == "selected_city" ? (model.selectedCity ?? "map_area") : "map_area")
        let region = currentRegion ?? model.cameraPosition.region
        onAskArea(CompanionHomeAreaScope(area: area,
            query: searchQuery.isEmpty ? nil : searchQuery, category: model.selectedCategory?.rawValue,
            experienceIDs: Array(model.visibleExperiences.prefix(100)).map(\.id),
            latitudeDelta: region?.span.latitudeDelta, longitudeDelta: region?.span.longitudeDelta))
    }

    private var mapControls: some View {
        CompanionGlassGroup {
            HStack(alignment: .center, spacing: 8) {
                Button {
                    filterOptions = level == .collapsed || page != .browse ? true : !filterOptions
                    page = .browse
                    expand()
                } label: {
                    Label(companionText("companion.panel.filters", "展开筛选"), systemImage: "line.3.horizontal.decrease")
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                        .companionGlass(in: Circle())
                        .overlay(alignment: .topTrailing) {
                            if model.selectedCategory != nil {
                                Circle().fill(CompanionHomeStyle.accent).frame(width: 7, height: 7)
                                    .padding(3).accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(filterOptions ? .isSelected : [])
                .accessibilityIdentifier("companion.panel.filters")
                Spacer(minLength: 0)
                Button {
                    locationRequested = true
                    if location.authorizationStatus == .notDetermined { location.requestPermission() }
                    else { location.startUpdating() }
                    model.recenterOnUser()
                } label: {
                    Image(systemName: "location").font(.system(size: 18, weight: .medium))
                        .frame(width: 44, height: 44).companionGlass(in: Circle())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(width: 44, height: 44)
                .accessibilityLabel(companionText("companion.nearby.locate", "定位到我"))
                .accessibilityIdentifier("companion.nearby.locate")
            }
        }
        .frame(height: 44)
        .accessibilityElement(children: .contain)
    }

    private var collapsedSummary: some View {
        HStack(spacing: 8) {
            summaryOpen
            expandControl
        }
    }

    private var summaryOpen: some View {
        Button {
                if routeSession.active != nil && page == .route { page = .route }
                else if place != nil { page = .place }
                else { page = .browse }
                expand()
            } label: {
                Text(collapsedTitle).font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("companion.panel.open")
    }

    private var expandControl: some View {
        Button { expand() } label: {
                Image(systemName: "chevron.up").font(.system(size: 17))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(companionText("companion.panel.expand", "展开附近面板"))
            .accessibilityIdentifier("companion.panel.expand")
    }

    private var collapsedTitle: String {
        if page == .route, let active = routeSession.active { return active.placeName }
        if let place { return place.shortName }
        return store.composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? companionText("companion.panel.prompt", "想去哪里…")
            : companionText("companion.panel.resumeDraft", "继续编辑草稿")
    }

    private var cityButton: some View {
        Button {
            sheet = .cities(model, onSelect: {
                if locationRequested { location.stopUpdating() }
                locationRequested = false
            })
        } label: {
            HStack(spacing: 4) {
                Text(currentCityName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9)
            .foregroundStyle(CompanionHomeStyle.ink)
            .frame(minWidth: 44, maxWidth: typeSize.isAccessibilitySize ? nil : 124, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(currentCityName)
        .accessibilityIdentifier("companion.nearby.city")
    }

    @ViewBuilder private var panelContent: some View {
        if typeSize.isAccessibilitySize || filterOptions {
            ScrollView(.horizontal, showsIndicators: false) {
                CompanionMapFilters(selected: model.selectedCategory, isFavoriteFilter: model.isFavoriteFilter, onSelect: selectCategory)
            }.frame(height: typeSize.isAccessibilitySize ? 72 : 44).padding(.vertical, 6)
        }
        switch page {
        case .place:
            if let place { placePeek(place) } else { browseContent }
        case .route:
            if let active = routeSession.active { routeContent(active) } else { browseContent }
        case .browse: browseContent
        }
        if let error = routeSession.errorMessage {
            HStack(alignment: .top, spacing: 6) {
                Text(error).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                Button { routeSession.clearError() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }.accessibilityLabel(companionText("companion.dismiss_notice", "关闭提示"))
            }.foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
        if locationRequested && (location.authorizationStatus == .denied || location.authorizationStatus == .restricted) {
            Text(companionText("companion.nearby.locationDenied", "定位未开启，仍可移动地图查看。可在系统设置中更改权限。"))
                .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk).padding(.vertical, 8)
        }
    }

    private var panelHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) { panelTitle; Spacer(minLength: 0); panelActions }
            VStack(alignment: .leading, spacing: 4) { panelTitle; panelActions }
        }
    }

    private var panelTitle: some View {
        Text(companionText(model.mapBrowseMode == .saved ? "map.workspace.saved" : "map.workspace.nearby",
                           model.mapBrowseMode == .saved ? "收藏" : "附近"))
            .font(.headline).frame(minHeight: 44)
    }

    private var panelActions: some View {
        Button { collapse() } label: {
            Image(systemName: "chevron.down").font(.system(size: 17))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(CompanionHomeStyle.secondaryInk)
        .accessibilityLabel(companionText("companion.panel.collapse", "收起面板"))
        .accessibilityIdentifier("companion.panel.collapse")
    }

    private var browseContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: askCurrentArea) {
                Label(companionText("companion.map.askArea", "问问这片区域"), systemImage: "bubble.left")
                    .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }.accessibilityIdentifier("companion.map.askArea")
                .disabled(model.agentSearchOrigin == nil)
            if let active = routeSession.active {
                Button { page = .route; expand() } label: {
                    Label(active.placeName, systemImage: "figure.walk")
                        .font(.subheadline).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }.accessibilityIdentifier("companion.route.open")
            }
            if model.visibleExperiences.isEmpty {
                if model.isSearchingWeb {
                    Text(companionText("companion.progress.search", "正在查找地点…"))
                        .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                } else if model.mapBrowseMode == .nearby,
                          let outcome = model.lastWebSearchResult, outcome.matches(searchQuery) {
                    Text(outcome.message).font(.subheadline)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .accessibilityIdentifier("companion.map.searchOutcome")
                    if outcome.status == .failed {
                        Button(companionText("companion.map.retrySearch", "重试这次搜索"), action: performSearch)
                            .frame(minHeight: 44)
                    } else {
                        Button(companionText("companion.map.editSearch", "修改搜索词")) { showsSearch = true }
                            .frame(minHeight: 44)
                    }
                } else if model.mapBrowseMode == .saved {
                    Text(companionText("map.workspace.empty.saved", "这个范围还没有收藏，可以切回附近挑选地点。"))
                        .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    Button(companionText("companion.map.browseNearby", "看看附近")) { model.setMapBrowseMode(.nearby) }
                        .frame(minHeight: 44)
                } else if model.messageResultIDs != nil {
                    Text(companionText("companion.map.sourceMissing", "这条回答的地点资料暂不可用，可回到原对话继续核对。"))
                        .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    if store.mapSource != nil {
                        Button(companionText("map.workspace.source.return", "回到原对话"), action: onReturnToSource)
                            .frame(minHeight: 44)
                    }
                } else {
                    Text(companionText("companion.nearby.empty", "这片区域还没有收录的体验，移动地图看看"))
                        .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    Button(companionText("companion.filter.clear", "清除筛选")) {
                        model.clearFilters(); model.refreshWorkspaceMapPreservingCamera()
                    }.frame(minHeight: 44)
                }
            } else {
                ForEach(model.visibleExperiences) { experience in
                    Button { choose(experience) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: experience.category.symbol).font(.subheadline).frame(width: 24)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(experience.shortName).font(.headline).fixedSize(horizontal: false, vertical: true)
                                Text(sourceStatus(experience)).font(.caption).foregroundStyle(CompanionHomeStyle.secondaryInk)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption)
                        }.frame(maxWidth: .infinity, minHeight: 52, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("companion.nearby.place.\(experience.id)")
                    Divider().accessibilityHidden(true)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.nearby.candidates")
    }

    private func placePeek(_ experience: Experience) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(experience.shortName).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            Text(sourceStatus(experience)).font(.caption).foregroundStyle(CompanionHomeStyle.secondaryInk)
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) { askPlaceButton(experience); saveButton(experience) }
            } else {
                HStack(spacing: 12) { askPlaceButton(experience); saveButton(experience) }
            }
            Text(CompanionPlacePresentation.summary(experience.oneLiner,
                chinese: LanguageService.shared.effectiveLocale.language.languageCode?.identifier == "zh"))
                .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk).lineLimit(2)
            if let distance = CompanionPlacePresentation.distance(to: experience.coordinate, from: distanceOrigin, usesGPS: hasFreshGPS) {
                Text(distance).font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            detailButton(experience)
            Button {
                Task { if await routeSession.start(experience: experience, cityCode: experience.location.cityCode) { page = .route; expand() } }
            } label: {
                Label(companionText("companion.route.start", "开始前往这里"), systemImage: "figure.walk")
                    .font(.subheadline).frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityIdentifier("companion.route.start")
            .disabled(routeSession.isUpdating)
        }.padding(.top, 8)
    }

    private func askPlaceButton(_ experience: Experience) -> some View {
        Button { onAskPlace(experience) } label: {
            Label(companionText("map.workspace.askSelected", "聊聊这里"), systemImage: "bubble.left")
                .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(CompanionHomeStyle.paper)
                .background(CompanionHomeStyle.ink, in: Capsule())
        }.buttonStyle(.plain).accessibilityIdentifier("companion.map.askPlace")
    }

    private func detailButton(_ experience: Experience) -> some View {
        Button { sheet = .place(experience, distanceOrigin: distanceOrigin, usesGPS: hasFreshGPS) } label: {
            Text(companionText("companion.panel.detail", "查看地点")).font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18).frame(minHeight: 44)
                .foregroundStyle(CompanionHomeStyle.paper).background(CompanionHomeStyle.ink, in: Capsule())
        }.buttonStyle(.plain).accessibilityIdentifier("companion.panel.detail")
    }
    private func saveButton(_ experience: Experience) -> some View {
        let saved = preferences.favoritedExperiences.contains(experience.id)
        return Button { preferences.toggleFavorite(experience.id) } label: {
            Label(saved ? companionText("companion.place.favorited", "已收藏") : companionText("companion.nearby.saved", "收藏"),
                  systemImage: saved ? "heart.fill" : "heart").font(.subheadline)
                .padding(.horizontal, 12).frame(minHeight: 44)
        }.buttonStyle(.plain).accessibilityIdentifier("companion.panel.save")
            .accessibilityAddTraits(saved ? .isSelected : [])
    }

    private func routeContent(_ active: CompanionRouteProgress) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(companionText("companion.route.active", "路线进行中"), systemImage: "figure.walk").font(.subheadline)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
            Text(active.placeName).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            Text(String(format: companionText("companion.route.progress", "第 %d 站，共 %d 站"), active.stopIndex + 1, active.totalStops))
                .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
            Text(companionText("companion.route.timeUnknown", "时间待更新 · 到达后请标记"))
                .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk).fixedSize(horizontal: false, vertical: true)
            Button { Task { _ = await routeSession.arrived() } } label: {
                Label(companionText("companion.route.arrived", "标记已到达"), systemImage: "checkmark")
                    .frame(maxWidth: .infinity, minHeight: 44).foregroundStyle(CompanionHomeStyle.paper)
                    .background(CompanionHomeStyle.ink, in: Capsule())
            }.buttonStyle(.plain).accessibilityIdentifier("companion.route.arrived")
                .disabled(routeSession.isUpdating)
            Button(companionText("companion.route.end", "结束这次路线")) { endingRoute = true }
                .disabled(routeSession.isUpdating)
                .frame(minHeight: 44).accessibilityIdentifier("companion.route.end")
                .confirmationDialog(companionText("companion.route.endQuestion", "结束这次路线？"), isPresented: $endingRoute, titleVisibility: .visible) {
                    Button(companionText("companion.route.end", "结束这次路线")) { Task { _ = await routeSession.end() } }
                    Button(companionText("companion.common.cancel", "取消"), role: .cancel) {}
                }
            if !routeSession.islandAvailable {
                Text(companionText("companion.route.islandUnavailable", "实时活动暂不可用，路线仍保留在这里。"))
                    .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
        }.padding(.top, 8).accessibilityElement(children: .contain)
            .accessibilityIdentifier("companion.route.active")
    }

    private func selectCategory(_ value: ExperienceCategory) {
        model.selectWorkspaceCategory(model.selectedCategory == value ? nil : value)
        selectedPlaceID = nil; page = .browse
    }
    private func consumeRouteReveal() {
        guard isActive, routeSession.wantsRoutePresentation, routeSession.active != nil else { return }
        footprintsActive = false
        page = .route
        expand()
        routeSession.acknowledgeReveal()
    }
    private func choose(_ experience: Experience) {
        model.selectWorkspaceExperience(experience)
        model.focusOnExperience(experience)
        selectedPlaceID = experience.id; page = .place; expand()
    }
    private func expand() {
        withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.94)) {
            controlsVisible = true
            level = .expanded
        }
    }

    private func hideMapChrome() {
        guard controlsVisible, !voiceOver, !keyboardVisible, !typeSize.isAccessibilitySize else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
            controlsVisible = false
            if !footprintsActive && page != .route { level = .collapsed }
        }
    }

    private func revealMapChrome() {
        guard !controlsVisible else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            controlsVisible = true
        }
    }
    #if DEBUG
    private func traceGlobalResign(_ reason: String, phase: String) {
        Self.inputLog.debug("event=nearby-global-resign reason=\(reason, privacy: .public) phase=\(phase, privacy: .public) active=\(isActive)")
    }
    private static let inputLog = Logger(subsystem: "com.solocompass.voice-composer", category: "focus")
    #endif
    private func collapse() {
        #if DEBUG
        traceGlobalResign("collapse", phase: "before")
        #endif
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #if DEBUG
        traceGlobalResign("collapse", phase: "after")
        #endif
        withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.94)) { level = .collapsed }
    }
    private func sourceStatus(_ experience: Experience) -> String {
        experience.sources.contains(where: { $0.url != nil })
            ? companionText("companion.place.sourceAvailable", "附来源链接 · 详情可核对")
            : companionText("companion.place.sourceUnverified", "收录资料 · 出发前请核实")
    }
    private var currentCityName: String {
        guard let city = model.availableCities.first(where: { $0.code == model.selectedCity }) else {
            return companionText("companion.city.choose", "选择城市")
        }
        if let center = currentRegion?.center,
           CLLocation(latitude: center.latitude, longitude: center.longitude).distance(
               from: CLLocation(latitude: city.center.latitude, longitude: city.center.longitude)) > 25_000 {
            return companionText("companion.map.area", "这片地图")
        }
        return CompanionPlacePresentation.cityName(code: city.code, fallback: city.name)
    }
    private var hasFreshGPS: Bool {
        guard locationRequested, let fix = location.currentLocation, fix.horizontalAccuracy >= 0,
              abs(fix.timestamp.timeIntervalSinceNow) < 300 else { return false }
        return location.authorizationStatus == .authorizedWhenInUse || location.authorizationStatus == .authorizedAlways
    }
    private var distanceOrigin: CLLocationCoordinate2D? {
        hasFreshGPS ? location.currentLocation?.coordinate : (mapCenter ?? model.cameraPosition.region?.center)
    }
    private func annotationTitle(_ item: MapItem) -> String {
        switch item { case .single(let value): return value.shortName; case .cluster(let cluster): return "\(cluster.count)" }
    }
    private func annotationID(_ item: MapItem) -> String {
        switch item { case .single(let value): return "companion.nearby.pin.\(value.id)"; case .cluster(let cluster): return "companion.nearby.cluster.\(cluster.id)" }
    }
    private func marker(_ item: MapItem) -> some View {
        let selected: Bool
        if case .single(let value) = item { selected = selectedPlaceID == value.id } else { selected = false }
        return Group {
            switch item {
            case .single(let value): Image(systemName: value.category.symbol)
            case .cluster(let cluster): Text("\(cluster.count)").fontWeight(.semibold)
            }
        }
        .font(selected ? .body : .caption)
        .foregroundStyle(CompanionHomeStyle.paper)
        .frame(width: selected ? 40 : 28, height: selected ? 40 : 28)
        .background(CompanionHomeStyle.ink.opacity(selected ? 1 : 0.7), in: Circle())
        .overlay(Circle().strokeBorder(.background, lineWidth: 2))
    }
    private func select(_ item: MapItem) {
        switch item {
        case .single(let value): choose(value)
        case .cluster(let cluster):
            model.cameraPosition = .region(MKCoordinateRegion(center: cluster.coordinate,
                span: MKCoordinateSpan(latitudeDelta: max(model.currentSpanLatitudeDelta / 3, 0.005),
                                       longitudeDelta: max(model.currentSpanLatitudeDelta / 3, 0.005))))
        }
    }
}

func companionMapText(_ key: String, _ fallback: String) -> String {
    NSLocalizedString(key, value: fallback, comment: "Continuous companion map and people")
}

private struct CompanionMapHeaderHeight: PreferenceKey {
    static let defaultValue: CGFloat = 160
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct CompanionMapControlsHeight: PreferenceKey {
    static let defaultValue: CGFloat = 44
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
