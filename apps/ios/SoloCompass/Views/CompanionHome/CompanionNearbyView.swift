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
    let placement: CompanionHomeLayout.MapPlacement
    let desktop: Bool
    var onModelReady: ((MapViewModel) -> Void)? = nil
    var onConversation: () -> Void
    var onReturnToSource: () -> Void = {}
    var onAskPlace: (Experience) -> Void = { _ in }
    var onAskArea: (CompanionHomeAreaScope) -> Void = { _ in }
    var messageRevealToken = 0
    var footprintsRevealToken = 0
    @Environment(LocationService.self) private var location
    @Environment(ExperienceService.self) private var experiences
    @Environment(AIService.self) private var ai
    @Environment(UserPreferences.self) private var preferences
    @State private var model: MapViewModel?

    var body: some View {
        Group {
            if let model {
                CompanionNearbyMap(sheet: $sheet, store: store, routeSession: routeSession,
                    placement: placement, desktop: desktop,
                    location: location, model: model,
                    onModelReady: onModelReady, onConversation: onConversation,
                    onReturnToSource: onReturnToSource, onAskPlace: onAskPlace, onAskArea: onAskArea,
                    messageRevealToken: messageRevealToken, footprintsRevealToken: footprintsRevealToken)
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
    let placement: CompanionHomeLayout.MapPlacement
    let desktop: Bool
    let location: LocationService
    @Bindable var model: MapViewModel
    var onModelReady: ((MapViewModel) -> Void)?
    var onConversation: () -> Void
    var onReturnToSource: () -> Void = {}
    var onAskPlace: (Experience) -> Void = { _ in }
    var onAskArea: (CompanionHomeAreaScope) -> Void = { _ in }
    var messageRevealToken = 0
    var footprintsRevealToken = 0
    @State private var didReportModel = false
    @State private var hasActivatedMap = false
    @State private var consumedMessageRevealToken = 0
    @State private var viewport = MapInteractionCoordinator()
    @State private var coordinateSpace = MapKitCoordinateSpace.shared
    @State private var nearbyPresentation = MapCoordinatePresentation()
    @State private var footprintPresentation = MapCoordinatePresentation(allowUnalignedFraming: true)
    @State private var locationRequested = false
    @State private var hasOpenedNearby = false
    @State private var pendingLocationCenter: LocationCenter?
    @State private var locationClock = Date.distantPast
    @State private var explicitLocationRequest = false
    @State private var locationTimedOut = false
    @State private var areaLabels: [AreaCell: String] = [:]
    private enum LocationCenter { case nearby, footprints }
    @State private var mapCenter: CLLocationCoordinate2D?
    @State private var lastCamera: MapCamera?
    @State private var currentRegion: MKCoordinateRegion?
    @State private var searchQuery = ""
    @State private var showsSearch = false
    @FocusState private var searchFocused: Bool
    @State private var searchTask: Task<Void, Never>?
    @State private var footprintLayer = FootprintMapState()
    @State private var footprintRecorder = FootprintRecorder.shared
    @State private var workspaceHeaderHeight: CGFloat = 160
    @State private var mapControlsHeight: CGFloat = 44
    @State private var selectedPlaceID: String?
    @State private var level: CompanionPanelLevel = .collapsed
    @State private var page: PanelPage = .browse
    @State private var controlsVisible = true
    @State private var keyboardVisible = false
    @State private var filterOverride: Bool?
    @State private var endingRoute = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(UserPreferences.self) private var preferences
    @Environment(ExperienceService.self) private var experiences

    private enum PanelPage { case browse, place, route }
    private var isActive: Bool { placement.isVisible }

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
        if footprintLayer.isActive {
            footprintMap
        } else {
            map
        }
    }

    var body: some View {
        mapLifecycle
            .onChange(of: location.latestForegroundSample) { _, _ in centerOnPendingLocation() }
            .onChange(of: location.accuracyAuthorization) { _, _ in centerOnPendingLocation() }
            .onChange(of: location.authorizationStatus) { _, status in
                if status == .denied || status == .restricted {
                    locationTimedOut = explicitLocationRequest && pendingLocationCenter != nil
                    pendingLocationCenter = nil
                    return
                }
                guard locationRequested && locationAuthorized else { return }
                if isActive && scenePhase == .active {
                    location.startUpdating()
                    centerOnPendingLocation()
                } else if desktop && !isActive {
                    location.stopUpdating(keepingChatRequest: scenePhase == .active)
                }
            }
            .task(id: foregroundFix?.expiresAt) {
                guard let deadline = foregroundFix?.expiresAt else { return }
                do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
                catch { return }
                locationClock = deadline
            }
            .task(id: isActive && scenePhase == .active && locationAuthorized ? pendingLocationCenter : nil) {
                guard isActive, let target = pendingLocationCenter, locationAuthorized, scenePhase == .active else { return }
                do { try await Task.sleep(for: .seconds(8)) }
                catch { return }
                guard pendingLocationCenter == target else { return }
                centerOnPendingLocation(allowApproximate: explicitLocationRequest)
                if pendingLocationCenter == target {
                    locationTimedOut = explicitLocationRequest
                    pendingLocationCenter = nil
                }
            }
            .onChange(of: model.selectedCity) { _, _ in
                // GPS may adopt a catalog city. This event does not revoke the map's location session.
                searchTask?.cancel()
                mapCenter = model.cameraPosition.region?.center
                currentRegion = model.cameraPosition.region
                selectedPlaceID = nil
                page = .browse
            }
            .onChange(of: model.mapBrowseMode) { _, _ in
                searchTask?.cancel()
            }
            .onChange(of: preferences.favoritedExperiences) { _, _ in
                model.refreshFavorites()
            }
            .onChange(of: footprintsRevealToken, initial: true) { _, request in
                if request != 0 { openFootprintsOnMap() }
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
                guard isActive, !desktop || searchFocused else { return }
                keyboardVisible = true
                if showsSearch { level = .collapsed } else { expand() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardVisible = false }
    }

    private var mapWorkspace: some View {
        Group {
        if hasActivatedMap || isActive {
        mapSurface
            .ignoresSafeArea(edges: desktop ? [] : [.top, .bottom])
            .overlay { GeometryReader { proxy in
                VStack(spacing: 8) {
                    VStack(spacing: 8) {
                        if footprintLayer.isActive { footprintToolbar } else { workspaceHeader }
                        locationStatus
                    }
                        .opacity(showsMapChrome ? 1 : 0)
                        .allowsHitTesting(showsMapChrome)
                        .accessibilityHidden(!showsMapChrome)
                        .background { GeometryReader { geometry in
                            Color.clear.preference(key: CompanionMapHeaderHeight.self, value: geometry.size.height)
                        } }
                    Spacer(minLength: 0)
                    if footprintLayer.isActive {
                        footprintPanel
                            .background { GeometryReader { geometry in
                                Color.clear.preference(key: CompanionMapControlsHeight.self, value: geometry.size.height)
                            } }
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
                    .frame(maxWidth: 520)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
                if isActive { hasActivatedMap = true; activateLocationIfNeeded() }
                if !didReportModel {
                    didReportModel = true
                    onModelReady?(model)
                    if routeSession.active != nil { page = .route }
                }
                consumeRouteReveal()
                consumeMessageReveal()
            }
            .onChange(of: placement) { previous, current in
                if !current.isVisible {
                    let isNarrowingConversation = previous == .inline && current == .collapsedConversation
                    if !isNarrowingConversation || !explicitLocationRequest { pendingLocationCenter = nil }
                    guard previous.isVisible else { return }
                    dismissMapKeyboard(reason: "inactive")
                    footprintLayer.presentedRoutePreview = nil
                    controlsVisible = true
                    if !desktop && sheet?.isMapTask == true { sheet = nil }
                    if locationRequested {
                        location.stopUpdating(keepingChatRequest: desktop && scenePhase == .active)
                    }
                } else if !previous.isVisible {
                    hasActivatedMap = true
                    consumeRouteReveal()
                    consumeMessageReveal()
                    activateLocationIfNeeded()
                } else if current == .dedicated && !hasOpenedNearby {
                    activateLocationIfNeeded()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                guard locationRequested else { return }
                if phase == .active && isActive { activateLocationIfNeeded() } else {
                    if phase == .background { pendingLocationCenter = nil }
                    location.stopUpdating()
                }
            }
            .onChange(of: model.cameraPosition, initial: true) { _, position in
                nearbyPresentation.request(position, fallback: model.exploreAnchorCoordinate, space: coordinateSpace)
            }
            .onChange(of: coordinateSpace.revision) { _, _ in recoverPresentedMaps() }
            .task(id: calibrationTargets) {
                await MapCalibrationTarget.refresh(calibrationTargets, using: coordinateSpace)
            }
            .task(id: viewportAreaCell) {
                if let cell = viewportAreaCell { await readAreaLabel(cell) }
            }
            .sheet(isPresented: $footprintLayer.showsJournal) { footprintJournal }
            .sheet(item: $footprintLayer.presentedRoutePreview) { FootprintRoutePreviewSheet(data: $0) }
            .onChange(of: footprintLayer.isActive) { _, active in
                if !active { footprintLayer.presentedRoutePreview = nil }
            }
            .task(id: footprintQuery) {
                if let query = footprintQuery { await loadFootprints(query) }
            }
            .task(id: footprintDrawingQuery) {
                if let query = footprintDrawingQuery { await projectFootprintDrawing(query) }
            }
            .onChange(of: footprintRecorder.historyScope) { _, _ in clearFootprintHistory() }
            .onDisappear { searchTask?.cancel(); if locationRequested { location.stopUpdating() } }
    }

    private var map: some View {
        Map(position: Binding(get: { nearbyPresentation.position }, set: { position in
            if let canonical = nearbyPresentation.receive(position, space: coordinateSpace),
               position.positionedByUser, canonical.coordinateCenter != nil {
                model.cameraPosition = canonical
            }
        })) {
            ForEach(Array(model.clusteredMapItems.prefix(50))) { item in
                if let coordinate = item.coordinate.flatMap({ coordinateSpace.mapCoordinate($0) }) {
                    Annotation(annotationTitle(item), coordinate: coordinate) {
                        Button { select(item) } label: {
                            marker(item).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(annotationAccessibilityTitle(item))
                        .accessibilityAddTraits(itemIsSelected(item) ? .isSelected : [])
                        .accessibilityIdentifier(annotationID(item))
                    }
                }
            }
            mapUserLocation
        }
        .mapStyle(MapStyleChoice.standard.mapStyle)
        .accessibilityIdentifier("companion.nearby.map")
        .onMapCameraChange(frequency: .continuous) { context in
            guard isActive, !footprintLayer.isActive else { return }
            let changed = lastCamera != context.camera
            lastCamera = context.camera
            // positionedByUser describes the last camera owner. A duplicate
            // MapKit callback while opening controls is not a new gesture.
            guard changed else { return }
            if nearbyPresentation.isGestureCamera {
                pendingLocationCenter = nil
                searchTask?.cancel()
                hideMapChrome()
            }
        }
        .onMapCameraChange(frequency: .onEnd) { context in
            guard isActive, !footprintLayer.isActive else { return }
            revealMapChrome()
            freezeNativeLocationCamera(nearbyPresentation, at: context.camera)
            let userInteraction = nearbyPresentation.isGestureCamera
            guard let canonical = nearbyPresentation.finish(context.region, space: coordinateSpace) else {
                if userInteraction {
                    mapCenter = nil
                    currentRegion = nil
                    model.invalidateWorkspaceViewport()
                    searchTask?.cancel()
                }
                return
            }
            settleNearby(canonical, userInteraction: userInteraction)
        }
    }

    private func settleNearby(_ region: MKCoordinateRegion, userInteraction: Bool) {
        mapCenter = region.center
        currentRegion = region
        if userInteraction || viewport.consumeRefresh(for: region) {
            model.settleWorkspaceViewport(region, userInteraction: userInteraction)
        } else {
            model.noteWorkspaceViewport(region, userInteraction: false)
        }
    }

    private var calibrationTargets: [MapCalibrationTarget] {
        #if DEBUG
        if FootprintRoutePreviewFixture.skipsCalibration { return [] }
        #endif
        guard isActive, scenePhase == .active else { return [] }
        let target = footprintLayer.isActive ? footprintPresentation.target : nearbyPresentation.target
        let footprintRegions = footprintLayer.isActive ? footprintLayer.day.calibrationCoordinates : []
        return MapCalibrationTarget.targets(for: [target, foregroundFix?.location.coordinate].compactMap { $0 } + footprintRegions)
    }

    private func requestFootprintFrame(_ position: MapCameraPosition) {
        footprintLayer.camera = position
        footprintLayer.drawingBounds = position.footprintDrawingBounds ?? .world
        footprintPresentation.request(position, fallback: model.exploreAnchorCoordinate, space: coordinateSpace)
    }

    private func recoverPresentedMaps() {
        if footprintLayer.isActive {
            if let region = footprintPresentation.recover(footprintLayer.camera, fallback: model.exploreAnchorCoordinate, space: coordinateSpace) {
                footprintLayer.drawingBounds = region.mapRectForDrawing
            }
        } else if let region = nearbyPresentation.recover(model.cameraPosition, fallback: model.exploreAnchorCoordinate, space: coordinateSpace) {
            if let position = nearbyPresentation.receive(nearbyPresentation.position, space: coordinateSpace),
               position.coordinateCenter != nil {
                model.cameraPosition = position
            }
            settleNearby(region, userInteraction: true)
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
                HStack(spacing: 0) {
                    TextField(companionText("companion.map.searchPlaceholder", "地点、咖啡馆、书店…"), text: $searchQuery)
                        .font(.body).submitLabel(.search).onSubmit(performSearch)
                        .focused($searchFocused)
                        .onAppear { if isActive { searchFocused = true } }
                        .accessibilityIdentifier("companion.map.searchField")
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                            searchFocused = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(companionText("companion.city.clear", "清除搜索"))
                        .accessibilityIdentifier("companion.map.clearSearch")
                    }
                    if model.isSearchingWeb {
                        ProgressView().frame(width: 44, height: 44)
                            .accessibilityLabel(companionText("companion.progress.search", "正在查找地点…"))
                    } else {
                        Button(action: performSearch) {
                            Image(systemName: "arrow.right.circle.fill")
                                .font(.title2).frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .tint(CompanionHomeStyle.accent)
                        .disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.agentSearchOrigin == nil)
                        .accessibilityLabel(companionText("companion.map.search", "搜索地点"))
                    }
                    if desktop {
                        CompanionIconButton(symbol: "xmark", label: companionText("companion.desktop.closeSearch", "关闭搜索")) {
                            showsSearch = false
                            dismissMapKeyboard(reason: "search-close")
                        }
                        .keyboardShortcut(isActive && sheet == nil && searchFocused
                            ? KeyboardShortcut(.escape, modifiers: []) : nil)
                        .accessibilityIdentifier("companion.desktop.closeSearch")
                    }
                }.padding(.leading, 14).companionGlass(in: Capsule())
            }
        }.padding(.top, 8)
    }

    private var searchButton: some View {
        let closesSearch = showsSearch && !desktop
        let label = closesSearch ? companionText("companion.desktop.closeSearch", "关闭搜索")
            : companionText("companion.map.search", "搜索地点")
        return Button {
            if desktop {
                showsSearch = true
                searchFocused = true
            } else {
                showsSearch.toggle()
                if !showsSearch { dismissMapKeyboard(reason: "search-toggle-close") }
            }
        } label: {
            Image(systemName: closesSearch ? "xmark" : "magnifyingglass").font(.system(size: 19, weight: .medium))
                .frame(width: 44, height: 44).companionGlass(in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(desktop && isActive && sheet == nil && showsMapChrome ? KeyboardShortcut("f") : nil)
        .help(label + (desktop ? " (⌘F)" : ""))
        .accessibilityLabel(label)
        .accessibilityIdentifier("companion.map.search")
    }

    private var footprintMap: some View {
        Map(position: Binding(get: { footprintPresentation.position }, set: { position in
            _ = footprintPresentation.receive(position, space: coordinateSpace)
        })) {
            FootprintMapContent(drawing: footprintLayer.drawing, selectedID: footprintLayer.selection,
                                title: FootprintText.title, selectionHint: "showOnMap") { id in
                footprintLayer.selection = footprintLayer.selection == id ? nil : id
            }
            mapUserLocation
        }
        .mapStyle(MapStyleChoice.standard.mapStyle)
        .accessibilityIdentifier("companion.map.footprints")
        #if DEBUG
        .accessibilityValue(Text(verbatim: String(footprintLayer.drawing.trails.count)))
        #endif
        .onMapCameraChange(frequency: .continuous) { context in
            guard isActive, footprintLayer.isActive, footprintLayer.lastCamera != context.camera else { return }
            footprintLayer.lastCamera = context.camera
            if footprintPresentation.isGestureCamera {
                pendingLocationCenter = nil
                footprintLayer.needsRecenter = footprintLayer.day.hasMap
                hideMapChrome()
            }
        }
        .onMapCameraChange(frequency: .onEnd) { context in
            guard isActive && footprintLayer.isActive else { return }
            freezeNativeLocationCamera(footprintPresentation, at: context.camera)
            if footprintPresentation.finish(context.region, space: coordinateSpace) != nil,
               let bounds = coordinateSpace.canonicalRect(context.rect) {
                footprintLayer.drawingBounds = bounds
            } else if footprintPresentation.isGestureCamera {
                // Used only to choose nearby saved entries. Projection still owns the overlay coordinates.
                footprintLayer.drawingBounds = context.rect
            }
            revealMapChrome()
        }
    }

    private var footprintToolbar: some View {
        HStack(spacing: 8) {
            Button {
                pendingLocationCenter = nil
                footprintLayer.isActive = false
                revealMapChrome()
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .companionGlass(in: Circle())
            .accessibilityLabel(FootprintText.text("backToMap"))
            .help(FootprintText.text("backToMap"))
            .accessibilityIdentifier("companion.map.footprints.back")

            HStack(spacing: 0) {
                footprintFilterControl
                Divider().frame(height: 16).accessibilityHidden(true)
                FootprintSyncControl(showsStatusText: desktop)
            }
            .companionGlass(in: Capsule(), interactive: false)
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
    }

    private var footprintFilterControl: some View {
        HStack(spacing: 0) {
            Button { footprintLayer.showsFilters = true } label: {
                HStack(spacing: 7) {
                    Image(systemName: "slider.horizontal.3").font(.subheadline.weight(.medium))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(FootprintText.text("title")).font(.subheadline.weight(.semibold))
                        Text(footprintLayer.history.title(for: footprintLayer.filter))
                            .font(.caption2)
                            .foregroundStyle(footprintLayer.filter.isActive ? FootprintStyle.accent : CompanionHomeStyle.secondaryInk)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(footprintLayer.filter.isActive ? FootprintStyle.accent : CompanionHomeStyle.ink)
            .accessibilityLabel(FootprintText.text("filterTitle"))
            .accessibilityValue(footprintLayer.history.title(for: footprintLayer.filter))
            .accessibilityIdentifier("companion.map.footprints.filter")
            .help(FootprintText.text("filterTitle"))
            .popover(isPresented: $footprintLayer.showsFilters, attachmentAnchor: .point(.bottomTrailing), arrowEdge: .top) {
                FootprintFilterSheet(history: footprintLayer.history, filter: footprintLayer.filter, desktop: desktop,
                                     apply: setFootprintFilter)
            }

            if footprintLayer.filter.isActive {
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
    }

    private var footprintPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            if footprintLayer.visibleCities.count > 1 {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(footprintLayer.visibleCities) { city in
                            Button {
                                var filter = footprintLayer.filter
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
            if let selection = selectedFootprint {
                VStack(alignment: .leading, spacing: 1) {
                    Text(FootprintText.title(selection)).font(.footnote.weight(.semibold)).lineLimit(1)
                    Text(footprintSelectionTime(selection)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.horizontal, 11).padding(.vertical, 5)
                .companionGlass(in: RoundedRectangle(cornerRadius: 12), interactive: false)
                .accessibilityElement(children: .combine)
            }
            footprintResultActions
        }
    }

    private var footprintResultActions: some View {
        ViewThatFits(in: .horizontal) {
            footprintActionRow(showJournalTitle: true)
            footprintActionRow(showJournalTitle: false)
        }
        .foregroundStyle(CompanionHomeStyle.ink)
    }

    private func footprintActionRow(showJournalTitle: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                if footprintLayer.loadFailed { footprintLayer.retry += 1 }
                else if footprintLayer.filter.isActive && footprintLayer.days.isEmpty && footprintRecorder.hasStarted { footprintLayer.showsFilters = true }
                else { footprintLayer.showsJournal = true }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: footprintLayer.loadFailed ? "arrow.clockwise" : "book.closed")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(FootprintStyle.accent)
                    if showJournalTitle {
                        Text(footprintJournalTitle).font(.subheadline.weight(.semibold))
                            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, showJournalTitle ? 12 : 0)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(footprintLayer.loadedFilter != footprintLayer.filter && !footprintLayer.loadFailed)
            .companionGlass(in: Capsule(), interactive: false)
            .accessibilityLabel(footprintJournalTitle)
            .accessibilityIdentifier("companion.map.footprints.journal")
            Spacer(minLength: 0)
            Button { requestLocationCenter(.footprints) } label: {
                Image(systemName: "location").font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .companionGlass(in: Circle())
            .accessibilityLabel(companionText("companion.nearby.locate", "定位到我"))
            .accessibilityIdentifier("companion.map.footprints.locate")
            if !footprintLayer.day.routes.isEmpty {
                Button {
                    pendingLocationCenter = nil
                    footprintLayer.selection = nil
                    if let latest = footprintLayer.recentFrame {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { requestFootprintFrame(latest.position) }
                    }
                    footprintLayer.needsRecenter = true
                } label: {
                    Image(systemName: "clock.arrow.circlepath").font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 44).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .companionGlass(in: Circle())
                .accessibilityLabel(FootprintText.text("recentTrail"))
                .accessibilityIdentifier("companion.map.footprints.recent")
            }
            if footprintLayer.needsRecenter {
                Button {
                    pendingLocationCenter = nil
                    footprintLayer.selection = nil
                    if let position = footprintLayer.fitFrame?.position {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { requestFootprintFrame(position) }
                    }
                    footprintLayer.needsRecenter = false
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
    }

    private var footprintJournalTitle: String {
        if footprintLayer.loadFailed { return FootprintText.text("filterRetry") }
        if footprintLayer.loadedFilter != footprintLayer.filter { return FootprintText.text("filterLoading") }
        if footprintLayer.filter.isActive && footprintLayer.days.isEmpty && footprintRecorder.hasStarted {
            return FootprintText.text("filterNoMatches")
        }
        return FootprintText.text(desktop || footprintRecorder.hasStarted || !footprintLayer.days.isEmpty ? "mapJournal" : "enable")
    }

    private var selectedFootprint: FootprintEntry? {
        footprintLayer.selection.flatMap { id in footprintLayer.day.rows.first { $0.id == id } }
    }

    private func footprintSelectionTime(_ selection: FootprintEntry) -> String {
        let date = footprintLayer.days.count > 1 ? selection.date.formatted(.dateTime.month(.abbreviated).day()) : nil
        return [date, FootprintText.timeLabel(selection), selection.displayedMinutes.map(FootprintText.durationLabel)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private var footprintSummaryDetail: String {
        if footprintLayer.loadFailed { return FootprintText.text("storageError") }
        if footprintLayer.loadedFilter != footprintLayer.filter { return FootprintText.text("filterLoading") }
        let visits = footprintLayer.days.reduce(0) { $0 + $1.stops }
        let photos = footprintLayer.days.reduce(0) { $0 + $1.photos }
        let segments = footprintLayer.day.routes.count
        let metrics = [
            footprintLayer.days.count > 1
                ? String.localizedStringWithFormat(FootprintText.text("filterDays"), footprintLayer.days.count) : nil,
            visits > 0 ? String.localizedStringWithFormat(FootprintText.text("visitCount"), visits) : nil,
            photos > 0 ? String.localizedStringWithFormat(FootprintText.text("photoCount"), photos) : nil,
            segments > 0 ? String.localizedStringWithFormat(FootprintText.text("segmentCount"), segments) : nil,
            segments == 0 && !footprintLayer.day.isolatedPoints.isEmpty
                ? String.localizedStringWithFormat(FootprintText.text("pointCount"), footprintLayer.day.isolatedPoints.count) : nil
        ].compactMap { $0 }
        if footprintLayer.loadingPhotos || footprintRecorder.importingFavorites {
            return (metrics + [FootprintText.text("loadingPhotos")]).joined(separator: " · ")
        }
        return metrics.isEmpty ? FootprintText.text(footprintLayer.filter.isActive ? "filterNoMatches" : "filterEmpty")
            : metrics.joined(separator: " · ")
    }

    private func openFootprintsOnMap() {
        guard !footprintLayer.isActive else { return }
        pendingLocationCenter = nil
        searchTask?.cancel()
        revealMapChrome()
        footprintLayer.lastCamera = nil
        footprintLayer.centeredOnRequest = false
        let frame = footprintLayer.filter.isActive ? footprintLayer.fitFrame : footprintLayer.recentFrame ?? footprintLayer.fitFrame
        let local = footprintLayer.filter.isActive ? nil : reliableLocationCoordinate.flatMap { footprintLayer.day.localRouteRegion(near: $0) }
        let initial = local.map(MapCameraPosition.region) ?? frame?.position ?? model.cameraPosition
        requestFootprintFrame(initial)
        footprintLayer.needsRecenter = !footprintLayer.filter.isActive && footprintLayer.recentFrame != nil
        footprintLayer.isActive = true
    }

    private struct FootprintQuery: Equatable {
        let scope: String
        let filter: FootprintFilter
        let today: Date
        let retry: Int
        let epoch: Int
    }

    private var footprintQuery: FootprintQuery? {
        guard footprintLayer.isActive, isActive, scenePhase == .active else { return nil }
        return FootprintQuery(scope: footprintRecorder.historyScope,
                              filter: footprintLayer.filter, today: Calendar.current.startOfDay(for: Date()), retry: footprintLayer.retry,
                              epoch: footprintLayer.epoch)
    }

    private func setFootprintFilter(_ filter: FootprintFilter) {
        if footprintLayer.setFilter(filter) { pendingLocationCenter = nil }
    }

    private func clearFootprintHistory() {
        footprintLayer.clearHistory()
        requestFootprintFrame(model.cameraPosition)
    }

    private func loadFootprints(_ query: FootprintQuery) async {
        #if DEBUG
        if FootprintRoutePreviewFixture.isEnabled {
            let entries = FootprintRoutePreviewFixture.entries(today: query.today)
            await publishFootprintHistory(FootprintHistory(entries: entries, cities: footprintCities), query: query)
            return
        }
        #endif
        var attemptedRevision: Int?
        while !Task.isCancelled && footprintQuery == query {
            let revision = footprintRecorder.revision
            if attemptedRevision != revision {
                attemptedRevision = revision
                let cities = footprintCities
                do {
                    footprintLayer.loadFailed = false
                    if footprintLayer.historyRevision == nil {
                        footprintLayer.loadingPhotos = true
                        let movement = try await footprintRecorder.history(cities: cities, includePhotos: false)
                        await publishFootprintHistory(movement, query: query)
                    }
                    guard !Task.isCancelled, footprintQuery == query else { return }
                    let history: FootprintHistory
                    if footprintLayer.historyRevision == revision {
                        history = footprintLayer.history
                    } else {
                        history = try await footprintRecorder.history(cities: cities, includePhotos: true)
                    }
                    await publishFootprintHistory(history, query: query)
                    guard !Task.isCancelled, footprintQuery == query else { return }
                    footprintLayer.historyRevision = revision
                    footprintLayer.loadingPhotos = false
                } catch {
                    guard !Task.isCancelled, footprintQuery == query else { return }
                    footprintLayer.loadFailed = true
                    footprintLayer.loadingPhotos = false
                }
            }
            // A photo batch arriving during a read cannot cancel that read.
            // Refresh only when the visible journal has a new stored revision.
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    private func publishFootprintHistory(_ history: FootprintHistory, query: FootprintQuery) async {
        let reframe = footprintLayer.loadedFilter != query.filter || !footprintLayer.day.hasMap
        let hadRoutes = !footprintLayer.day.routes.isEmpty
        let coordinate = reliableLocationCoordinate
        let task = Task.detached(priority: .userInitiated) {
            let selection = history.select(query.filter)
            let fit = selection.map.cameraFrame(focusRecent: false)
            let recent = selection.map.latestTrailFrame
            let hasNewRoutes = !hadRoutes && recent != nil
            let shouldFrame = reframe || hasNewRoutes
            let local = shouldFrame && !query.filter.isActive ? coordinate.flatMap { selection.map.localRouteRegion(near: $0) } : nil
            return (selection, fit, recent, local, shouldFrame)
        }
        let (selection, fit, recent, local, shouldFrame) = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, footprintQuery == query else { return }
        footprintLayer.history = history
        footprintLayer.loadedFilter = query.filter
        footprintLayer.day = selection.map
        footprintLayer.days = selection.days
        footprintLayer.visibleCities = selection.cities
        footprintLayer.fitFrame = fit
        footprintLayer.recentFrame = recent
        footprintLayer.drawingRevision += 1
        if let selectionID = footprintLayer.selection, !selection.map.rows.contains(where: { $0.id == selectionID }) {
            footprintLayer.selection = nil
        }
        if shouldFrame {
            if footprintLayer.centeredOnRequest || (footprintPresentation.isGestureCamera && !query.filter.isActive) {
                footprintLayer.needsRecenter = selection.map.hasMap
                return
            }
            footprintLayer.needsRecenter = !query.filter.isActive && recent != nil
            if let local {
                requestFootprintFrame(.region(local))
            } else if !query.filter.isActive, recent == nil, let coordinate {
                requestFootprintFrame(.region(selection.map.liveRegion(centeredOn: coordinate)))
                footprintLayer.needsRecenter = selection.map.hasMap
            } else {
                requestFootprintFrame((query.filter.isActive ? fit : recent ?? fit)?.position ?? model.cameraPosition)
            }
        }
    }

    private struct FootprintDrawingQuery: Equatable, Sendable {
        let revision: Int
        let calibration: UInt
        let bounds: MKMapRect

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.revision == rhs.revision && lhs.calibration == rhs.calibration &&
                lhs.bounds.minX == rhs.bounds.minX &&
                lhs.bounds.minY == rhs.bounds.minY && lhs.bounds.width == rhs.bounds.width && lhs.bounds.height == rhs.bounds.height
        }
    }

    private var footprintDrawingQuery: FootprintDrawingQuery? {
        guard footprintLayer.isActive, isActive, scenePhase == .active else { return nil }
        return FootprintDrawingQuery(revision: footprintLayer.drawingRevision, calibration: coordinateSpace.revision,
                                     bounds: footprintLayer.drawingBounds)
    }

    private func projectFootprintDrawing(_ query: FootprintDrawingQuery) async {
        let day = footprintLayer.day
        let projection = coordinateSpace.renderProjection()
        let task = Task.detached(priority: .userInitiated) {
            let drawing = day.drawing(in: query.bounds)
            let projected = ProjectedFootprintDrawing(drawing, projection: projection)
            let previewTrails = day.previewTrails(including: drawing.trails)
            let visibleIDs = Set(drawing.trails.map(\.id))
            let distantUnaligned = previewTrails.contains { trail in
                !visibleIDs.contains(trail.id) && trail.coordinates.contains { projection.coordinate(for: $0) == nil }
            }
            let preview = projected.routePreview(for: previewTrails, in: query.bounds,
                                                 hasOtherUnverifiedTrails: distantUnaligned)
            return (projected, preview)
        }
        let (drawing, preview) = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, footprintDrawingQuery == query else { return }
        footprintLayer.drawing = drawing
        footprintLayer.routePreview = preview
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
        let selectedDate = selectedFootprint?.date
        let singleDate = footprintLayer.days.count == 1 ? footprintLayer.days.first?.date : nil
        let constraints: ((Date) -> Set<UUID>)? = footprintLayer.filter.cityID == nil ? nil : { date in
            entries(on: date)
        }
        if let date = selectedDate ?? singleDate {
            FootprintJournalView(date: date, selectedID: footprintLayer.selection, fixedDay: true,
                                 allowedEntryIDs: constraints?(date))
        } else if !footprintLayer.days.isEmpty {
            FootprintHistoryJournal(days: footprintLayer.days, scope: footprintLayer.history.title(for: footprintLayer.filter),
                                    summary: footprintSummaryDetail, allowedEntryIDs: constraints)
        } else {
            FootprintJournalView()
        }
    }

    private func entries(on date: Date) -> Set<UUID> {
        Set(footprintLayer.day.entries.lazy.filter { Calendar.current.isDate($0.date, inSameDayAs: date) }.map(\.id))
    }

    private func performSearch() {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let origin = model.agentSearchOrigin else { return }
        pendingLocationCenter = nil
        model.searchThisArea()
        page = .browse
        expand()
        dismissMapKeyboard(reason: "search-submit")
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
        footprintLayer.isActive = false
        pendingLocationCenter = nil
        searchTask?.cancel()
        searchQuery = ""; showsSearch = false
        if desktop { dismissMapKeyboard(reason: "message-reveal") }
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

    // Keep categories within reach at accessibility sizes until someone makes a choice.
    private var showsFilters: Bool { filterOverride ?? typeSize.isAccessibilitySize }
    private var filtersVisible: Bool { level == .expanded && page == .browse && showsFilters }
    private var filterButtonTitle: String {
        filtersVisible
            ? companionText("companion.panel.hide_filters", "收起筛选")
            : companionText("companion.panel.filters", "展开筛选")
    }

    private var mapControls: some View {
        CompanionGlassGroup {
            HStack(alignment: .center, spacing: 8) {
                Button {
                    filterOverride = !filtersVisible
                    showResultsList()
                } label: {
                    Label(filterButtonTitle, systemImage: "line.3.horizontal.decrease")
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
                .accessibilityAddTraits(filtersVisible ? .isSelected : [])
                .accessibilityValue(model.selectedCategory?.localizedTitle ?? "")
                .help(filterButtonTitle)
                .accessibilityIdentifier("companion.panel.filters")
                Spacer(minLength: 0)
                Button { requestLocationCenter(.nearby) } label: {
                    Image(systemName: "location").font(.system(size: 18, weight: .medium))
                        .frame(width: 44, height: 44).companionGlass(in: Circle())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(width: 44, height: 44)
                .accessibilityLabel(companionText("companion.nearby.locate", "定位到我"))
                .accessibilityIdentifier("companion.nearby.locate")
                .help(companionText("companion.nearby.locate", "定位到我"))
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
        Button(action: expand) {
            HStack(spacing: 10) {
                Image(systemName: summarySymbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .frame(width: 36, height: 36)
                    .background(CompanionHomeStyle.accent.opacity(0.10), in: Circle())
                    .accessibilityHidden(true)
                Text(collapsedTitle).font(.headline).lineLimit(1)
                    .foregroundStyle(CompanionHomeStyle.ink)
                if page == .browse { resultCount }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(summaryAction)
        .accessibilityValue(summaryValue)
        .accessibilityIdentifier("companion.panel.open")
    }

    private var summaryAction: String {
        guard placement == .inline, page == .browse, model.mapBrowseMode == .nearby,
              model.messageResultIDs == nil, model.selectedCategory == nil else { return collapsedTitle }
        return companionText("companion.map.browseNearby", "看看附近")
    }

    private var summaryValue: String {
        guard page == .browse else { return "" }
        return model.isSearchingWeb
            ? companionText("companion.progress.search", "正在查找地点…")
            : model.visibleExperiences.count.formatted()
    }

    private var summarySymbol: String {
        if page == .route { return "figure.walk" }
        if page == .place, let place { return place.category.symbol }
        if let category = model.selectedCategory { return category.symbol }
        if model.mapBrowseMode == .saved { return "heart" }
        return model.messageResultIDs == nil ? "mappin.and.ellipse" : "list.bullet"
    }

    @ViewBuilder private var resultCount: some View {
        if model.isSearchingWeb {
            ProgressView().accessibilityLabel(companionText("companion.progress.search", "正在查找地点…"))
        } else {
            Text(model.visibleExperiences.count, format: .number)
                .font(.subheadline.monospacedDigit()).foregroundStyle(CompanionHomeStyle.secondaryInk)
                .lineLimit(1)
        }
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
        if page == .place, let place { return place.shortName }
        return model.selectedCategory?.localizedTitle ?? browseTitle
    }

    private var browseTitle: String {
        if model.mapBrowseMode == .saved { return companionText("map.workspace.saved", "收藏") }
        if model.messageResultIDs != nil { return companionText("map.workspace.results", "本次地点") }
        return companionText("map.workspace.nearby", "附近")
    }

    private func showResultsList() {
        model.selectWorkspaceExperience(nil)
        selectedPlaceID = nil
        page = .browse
        expand()
    }

    private var cityButton: some View {
        Button {
            sheet = .cities(model, onSelect: {
                pendingLocationCenter = nil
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
        if page == .browse && showsFilters {
            ScrollView(.horizontal, showsIndicators: false) {
                CompanionMapFilters(selected: model.selectedCategory, isFavoriteFilter: model.isFavoriteFilter, onSelect: selectCategory)
            }.fixedSize(horizontal: false, vertical: true).padding(.vertical, 6)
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
        HStack(spacing: 8) {
            if page == .browse {
                Text(browseTitle).font(.headline).accessibilityAddTraits(.isHeader)
                resultCount
            } else {
                Button(action: showResultsList) {
                    Label(browseTitle, systemImage: "chevron.backward")
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(CompanionHomeStyle.accent)
                .accessibilityIdentifier("companion.panel.backToList")
            }
            Spacer(minLength: 0)
            if page == .browse, model.selectedCategory != nil {
                Button { model.selectWorkspaceCategory(nil) } label: {
                    Label(companionText("companion.filter.clear", "清除筛选"), systemImage: "xmark.circle.fill")
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .help(companionText("companion.filter.clear", "清除筛选"))
                .accessibilityIdentifier("companion.panel.clearFilter")
            }
            panelActions
        }
        .lineLimit(1)
        .foregroundStyle(CompanionHomeStyle.ink)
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
        VStack(alignment: .leading, spacing: 6) {
            Button(action: askCurrentArea) {
                Label(companionText("companion.map.askArea", "问问这片区域"), systemImage: "bubble.left")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(.horizontal, 14)
                    .background(CompanionHomeStyle.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(CompanionHomeStyle.accent)
            .accessibilityIdentifier("companion.map.askArea")
            .disabled(model.agentSearchOrigin == nil)
            if let active = routeSession.active {
                Button { page = .route; expand() } label: {
                    Label(active.placeName, systemImage: "figure.walk")
                        .font(.subheadline).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }.accessibilityIdentifier("companion.route.open")
            }
            if model.isSearchingWeb {
                Text(companionText("companion.progress.search", "正在查找地点…"))
                    .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk).padding(.vertical, 12)
            } else if model.visibleExperiences.isEmpty {
                emptyResults
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.visibleExperiences) { experience in
                        resultRow(experience)
                        Divider().padding(.leading, 50).accessibilityHidden(true)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.nearby.candidates")
    }

    private var emptyResults: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.selectedCategory != nil {
                Text(companionText("map.filtered.empty.title", "没有符合此筛选的体验"))
                Button(companionText("companion.filter.clear", "清除筛选")) {
                    model.selectWorkspaceCategory(nil)
                }
            } else if model.mapBrowseMode == .saved {
                Text(companionText("map.workspace.empty.saved", "这个范围还没有收藏，可以切回附近挑选地点。"))
                Button(companionText("companion.map.browseNearby", "看看附近")) { model.setMapBrowseMode(.nearby) }
            } else if model.messageResultIDs != nil, let outcome = model.lastWebSearchResult, outcome.matches(searchQuery),
                      outcome.status == .failed || outcome.status == .empty {
                Text(outcome.message).accessibilityIdentifier("companion.map.searchOutcome")
                if outcome.status == .failed {
                    Button(companionText("companion.map.retrySearch", "重试这次搜索"), action: performSearch)
                        .disabled(model.agentSearchOrigin == nil)
                } else {
                    editSearchButton
                }
            } else if model.messageResultIDs != nil, store.mapSource != nil {
                Text(companionText("companion.map.sourceMissing", "这条回答的地点资料暂不可用，可回到原对话继续核对。"))
                Button(companionText("map.workspace.source.return", "回到原对话"), action: onReturnToSource)
            } else {
                Text(companionText("map.workspace.empty.results", "这个范围还没有匹配的地点。"))
                editSearchButton
            }
        }
        .font(.subheadline)
        .foregroundStyle(CompanionHomeStyle.secondaryInk)
        .buttonStyle(.bordered)
        .controlSize(.large)
        .tint(CompanionHomeStyle.accent)
        .padding(.vertical, 12)
    }

    private var editSearchButton: some View {
        Button(searchQuery.isEmpty ? companionText("companion.map.search", "搜索地点")
               : companionText("companion.map.editSearch", "修改搜索词")) {
            showsSearch = true
            searchFocused = true
        }
    }

    private func resultRow(_ experience: Experience) -> some View {
        Button { choose(experience) } label: {
            HStack(spacing: 12) {
                Image(systemName: experience.category.symbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .frame(width: 38, height: 38)
                    .background(CompanionHomeStyle.accent.opacity(0.09), in: Circle())
                    .accessibilityLabel(experience.category.localizedTitle)
                VStack(alignment: .leading, spacing: 4) {
                    Text(experience.shortName).font(.body.weight(.semibold))
                        .foregroundStyle(CompanionHomeStyle.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(sourceStatus(experience))
                        .font(.caption).foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if preferences.favoritedExperiences.contains(experience.id) {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 14)).foregroundStyle(CompanionHomeStyle.reactionHeart)
                        .accessibilityLabel(companionText("companion.place.favorited", "已收藏"))
                }
                Image(systemName: "chevron.forward")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("companion.nearby.place.\(experience.id)")
    }

    private func placePeek(_ experience: Experience) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(experience.shortName)
                        .font(.title3.weight(.semibold)).foregroundStyle(CompanionHomeStyle.ink)
                        .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                    if let distance = CompanionPlacePresentation.distance(to: experience.coordinate, from: distanceOrigin, usesGPS: hasFreshGPS) {
                        Text(distance).font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    }
                }
                Spacer(minLength: 0)
                saveButton(experience)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { askPlaceButton(experience); detailButton(experience) }
                VStack(spacing: 8) { askPlaceButton(experience); detailButton(experience) }
            }
            Text(experience.isUserCreated ? experience.oneLiner : CompanionPlacePresentation.summary(experience.oneLiner,
                chinese: LanguageService.shared.effectiveLocale.language.languageCode?.identifier == "zh"))
                .font(.subheadline).foregroundStyle(CompanionHomeStyle.ink).lineLimit(typeSize.isAccessibilitySize ? nil : 3)
            Text(sourceStatus(experience)).font(.caption).foregroundStyle(CompanionHomeStyle.secondaryInk)
            Button {
                Task { if await routeSession.start(experience: experience, cityCode: experience.location.cityCode) { page = .route; expand() } }
            } label: {
                Label(companionText("companion.route.start", "开始前往这里"), systemImage: "figure.walk")
                    .font(.subheadline).frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityIdentifier("companion.route.start")
            .disabled(routeSession.isUpdating)
        }.padding(.top, 6)
    }

    private func askPlaceButton(_ experience: Experience) -> some View {
        Button { onAskPlace(experience) } label: {
            Label(companionText("map.workspace.askSelected", "聊聊这里"), systemImage: "bubble.left")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(CompanionHomeStyle.paper)
                .background(CompanionHomeStyle.ink, in: RoundedRectangle(cornerRadius: 14))
        }.buttonStyle(.plain).accessibilityIdentifier("companion.map.askPlace")
    }

    private func detailButton(_ experience: Experience) -> some View {
        Button { sheet = .place(experience, distanceOrigin: distanceOrigin, usesGPS: hasFreshGPS) } label: {
            Text(companionText("companion.panel.detail", "查看地点")).font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(CompanionHomeStyle.ink)
                .background(CompanionHomeStyle.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 14))
        }.buttonStyle(.plain).accessibilityIdentifier("companion.panel.detail")
    }

    private func saveButton(_ experience: Experience) -> some View {
        let saved = preferences.favoritedExperiences.contains(experience.id)
        let title = saved ? companionText("companion.place.unsave", "取消收藏") : companionText("companion.place.favorite", "收藏地点")
        return Button { preferences.toggleFavorite(experience.id) } label: {
            Image(systemName: saved ? "heart.fill" : "heart")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(saved ? CompanionHomeStyle.reactionHeart : CompanionHomeStyle.ink)
                .frame(width: 44, height: 44)
                .background(CompanionHomeStyle.accent.opacity(0.09), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("companion.panel.save")
        .accessibilityAddTraits(saved ? .isSelected : [])
    }

    private func routeContent(_ active: CompanionRouteProgress) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "location.north.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .frame(width: 38, height: 38)
                    .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(companionText("companion.route.nextStop", "下一站"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    Text(active.placeName)
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: active.placeName)
                }
                Spacer(minLength: 0)
            }
            if active.totalStops > 1 {
                ProgressView(value: Double(active.stopIndex), total: Double(active.totalStops)) {
                    Text(String(format: companionText("companion.route.progress", "第 %d 站，共 %d 站"),
                                active.stopIndex + 1, active.totalStops))
                        .font(.caption)
                        .monospacedDigit()
                        .contentTransition(reduceMotion ? .identity : .numericText())
                }
                .tint(CompanionHomeStyle.accent)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: active.stopIndex)
            }
            Button {
                Task {
                    if await routeSession.arrived(expectedContextID: active.contextID, expectedStopIndex: active.stopIndex) {
                        Haptics.notify(.success)
                    }
                }
            } label: {
                Label(companionText("companion.route.arrived", "标记已到达"), systemImage: "checkmark")
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(CompanionHomeStyle.paper)
                    .background(CompanionHomeStyle.ink, in: Capsule())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityIdentifier("companion.route.arrived")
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
        guard isActive, routeSession.wantsRoutePresentation, let active = routeSession.active else { return }
        footprintLayer.isActive = false
        if let stop = experiences.getExperience(id: active.placeID) {
            model.focusOnExperience(stop, maximumSpan: MapViewModel.MapZoom.streetLevel)
        }
        page = .route
        expand()
        routeSession.acknowledgeReveal()
    }
    private func choose(_ experience: Experience) {
        pendingLocationCenter = nil
        searchTask?.cancel()
        model.selectWorkspaceExperience(experience)
        model.focusOnExperience(experience, maximumSpan: MapViewModel.MapZoom.streetLevel)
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
            if !footprintLayer.isActive && page != .route { level = .collapsed }
        }
    }

    private func revealMapChrome() {
        guard !controlsVisible else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            controlsVisible = true
        }
    }
    private func dismissMapKeyboard(reason: String) {
        if desktop {
            searchFocused = false
            keyboardVisible = false
            return
        }
        #if DEBUG
        traceGlobalResign(reason, phase: "before")
        #endif
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #if DEBUG
        traceGlobalResign(reason, phase: "after")
        #endif
    }

    #if DEBUG
    private func traceGlobalResign(_ reason: String, phase: String) {
        Self.inputLog.debug("event=nearby-global-resign reason=\(reason, privacy: .public) phase=\(phase, privacy: .public) active=\(isActive)")
    }
    private static let inputLog = Logger(subsystem: "com.solocompass.voice-composer", category: "focus")
    #endif
    private func collapse() {
        dismissMapKeyboard(reason: "collapse")
        withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.94)) { level = .collapsed }
    }
    private func sourceStatus(_ experience: Experience) -> String {
        experience.sources.contains(where: { CompanionPlacePresentation.sourceURL($0) != nil })
            ? companionText("companion.place.sourceAvailable", "附来源链接 · 详情可核对")
            : companionText("companion.place.sourceUnverified", "收录资料 · 出发前请核实")
    }
    private struct AreaCell: Hashable {
        let latitude: Int
        let longitude: Int

        init(_ coordinate: CLLocationCoordinate2D) {
            latitude = Int((coordinate.latitude * 100).rounded())
            longitude = Int((coordinate.longitude * 100).rounded())
        }
    }

    private var viewportAreaCell: AreaCell? {
        guard isActive, scenePhase == .active, !footprintLayer.isActive,
              !model.workspaceViewportUnverified,
              let region = currentRegion ?? model.cameraPosition.region, region.span.latitudeDelta < 1.5,
              CLLocationCoordinate2DIsValid(region.center) else { return nil }
        return AreaCell(region.center)
    }

    private func readAreaLabel(_ cell: AreaCell) async {
        guard areaLabels[cell] == nil else { return }
        do {
            try await Task.sleep(for: .milliseconds(300))
            let location = CLLocation(latitude: Double(cell.latitude) / 100, longitude: Double(cell.longitude) / 100)
            // A rounded map viewport is enough for a district/city label.
            let result = try await CLGeocoder().reverseGeocodeLocation(location, preferredLocale: .current)
            guard !Task.isCancelled, viewportAreaCell == cell, let address = result.first else { return }
            let city = address.locality ?? address.subAdministrativeArea ?? address.administrativeArea
            let district = address.subLocality
            let label = [district == city ? nil : district, city].compactMap { $0 }.joined(separator: " · ")
            guard !label.isEmpty else { return }
            if areaLabels.count >= 40 { areaLabels.removeAll(keepingCapacity: true) }
            areaLabels[cell] = label
        } catch { }
    }

    private var currentCityName: String {
        if let cell = viewportAreaCell, let label = areaLabels[cell] { return label }
        if let coordinate = currentRegion?.center ?? model.cameraPosition.region?.center {
            let center = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            let city = model.availableCities.map { city in
                (city, center.distance(from: CLLocation(latitude: city.center.latitude, longitude: city.center.longitude)))
            }.min { $0.1 < $1.1 }
            if let (city, distance) = city, distance < 45_000 {
                return CompanionPlacePresentation.cityName(code: city.code, fallback: city.name)
            }
        } else if let city = model.availableCities.first(where: { $0.code == model.selectedCity }) {
            return CompanionPlacePresentation.cityName(code: city.code, fallback: city.name)
        }
        return companionText("companion.city.choose", "选择城市")
    }

    private var locationAuthorized: Bool {
        location.authorizationStatus == .authorizedWhenInUse || location.authorizationStatus == .authorizedAlways
    }

    private var foregroundFix: LocationService.ForegroundFix? {
        guard locationRequested, isActive, scenePhase == .active else { return nil }
        return location.foregroundFix(now: max(Date(), locationClock))
    }

    private var reliableLocationCoordinate: CLLocationCoordinate2D? {
        guard let fix = foregroundFix, fix.quality == .reliable else { return nil }
        return fix.location.coordinate
    }

    private var hasFreshGPS: Bool { reliableLocationCoordinate != nil }

    @MapContentBuilder private var mapUserLocation: some MapContent {
        if locationRequested, locationAuthorized, isActive, scenePhase == .active {
            if let fix = foregroundFix, let coordinate = coordinateSpace.mapCoordinate(fix.location.coordinate) {
                MapCircle(center: coordinate, radius: fix.location.horizontalAccuracy)
                    .foregroundStyle(Color.blue.opacity(0.12))
                    .stroke(Color.blue.opacity(0.35), lineWidth: 1)
                if fix.quality == .reliable {
                    Annotation("", coordinate: coordinate, anchor: .center) { currentLocationDot }
                }
            } else if !ProcessInfo.processInfo.arguments.contains("-uiTestBypassLocationPrompt") {
                UserAnnotation()
            }
        }
    }

    private var currentLocationDot: some View {
        Circle().fill(.blue)
            .overlay { Circle().strokeBorder(.white, lineWidth: 2.5) }
            .frame(width: 16, height: 16)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(companionText("companion.nearby.currentPosition", "当前位置"))
            .accessibilityIdentifier("companion.map.currentPosition")
            .allowsHitTesting(false)
    }

    @ViewBuilder private var locationStatus: some View {
        if showsMapChrome {
            let preview = footprintLayer.isActive ? footprintLayer.routePreview : nil
            if let preview {
                FootprintRoutePreviewButton {
                    let bounds = footprintLayer.fitFrame?.position.footprintDrawingBounds ?? preview.bounds
                    footprintLayer.presentedRoutePreview = .init(trails: preview.trails, bounds: bounds)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if explicitLocationRequest, pendingLocationCenter != nil {
                locationStatusLabel("companion.location.finding")
            } else if foregroundFix?.quality == .approximate {
                locationStatusLabel("companion.location.approximate")
            } else if locationTimedOut, foregroundFix == nil {
                locationStatusLabel(locationAuthorized ? "companion.location.unavailable" : "companion.nearby.locationDenied")
            } else if model.workspaceViewportUnverified && !footprintLayer.isActive {
                locationStatusLabel("map.coordinates.unavailable")
            } else if preview == nil, !footprintLayer.isActive || footprintLayer.drawing.trails.isEmpty,
                      let target = footprintLayer.isActive ? footprintPresentation.target : nearbyPresentation.target,
                      coordinateSpace.mapCoordinate(target) == nil {
                locationStatusLabel(footprintLayer.isActive ? "footprints.mapUnavailable" : "map.coordinates.unavailable")
            }
        }
    }

    private func locationStatusLabel(_ key: String) -> some View {
        Text(NSLocalizedString(key, comment: "Status of the location shown on the map"))
            .font(.caption)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .companionGlass(in: Capsule(), interactive: false)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("companion.map.locationStatus")
    }

    private func activateLocationIfNeeded() {
        guard isActive, scenePhase == .active else { return }
        if placement == .dedicated && !hasOpenedNearby {
            hasOpenedNearby = true
            locationRequested = true
            if !footprintLayer.isActive, model.messageResultIDs == nil, routeSession.active == nil,
               model.mapBrowseMode == .nearby {
                pendingLocationCenter = .nearby
            }
        }
        if locationRequested && locationAuthorized {
            location.startUpdating()
            centerOnPendingLocation()
        }
    }

    private func requestLocationCenter(_ target: LocationCenter) {
        locationRequested = true
        explicitLocationRequest = true
        locationTimedOut = false
        pendingLocationCenter = target
        if location.authorizationStatus == .notDetermined {
            location.requestPermission()
        } else if locationAuthorized {
            location.startUpdating()
            if !hasFreshGPS { location.refreshForegroundFix() }
        } else {
            pendingLocationCenter = nil
            locationTimedOut = true
        }
        if target == .nearby { collapse() }
        centerOnPendingLocation()
    }

    private func centerOnPendingLocation(allowApproximate: Bool = false) {
        guard isActive, let target = pendingLocationCenter, scenePhase == .active,
              let fix = foregroundFix else { return }
        let precise = fix.quality == .reliable
        guard precise || (explicitLocationRequest && (allowApproximate || location.accuracyAuthorization == .reducedAccuracy)) else { return }
        let coordinate = fix.location.coordinate
        let broadSpan = max(1_000, fix.location.horizontalAccuracy * 3)
        let broadRegion = MKCoordinateRegion(center: coordinate, latitudinalMeters: broadSpan, longitudinalMeters: broadSpan)
        pendingLocationCenter = nil
        revealMapChrome()
        switch target {
        case .nearby:
            guard !footprintLayer.isActive else { return }
            if precise {
                model.followUserLocation(coordinate)
                mapCenter = coordinate
                currentRegion = model.cameraPosition.region
            } else {
                model.cameraPosition = .region(broadRegion)
            }
            nearbyPresentation.request(model.cameraPosition, fallback: coordinate, space: coordinateSpace)
            useNativeLocationCameraIfNeeded(nearbyPresentation, coordinate: coordinate)
        case .footprints:
            guard footprintLayer.isActive else { return }
            footprintLayer.selection = nil
            footprintLayer.centeredOnRequest = true
            footprintLayer.needsRecenter = footprintLayer.day.hasMap
            let region = precise ? footprintLayer.day.liveRegion(centeredOn: coordinate) : broadRegion
            requestFootprintFrame(.region(region))
            useNativeLocationCameraIfNeeded(footprintPresentation, coordinate: coordinate)
        }
    }

    private func useNativeLocationCameraIfNeeded(_ presentation: MapCoordinatePresentation, coordinate: CLLocationCoordinate2D) {
        guard coordinateSpace.mapCoordinate(coordinate) == nil else { return }
        let position = presentation.position
        presentation.position = .userLocation(followsHeading: false, fallback: position.fallbackPosition ?? position)
    }

    private func freezeNativeLocationCamera(_ presentation: MapCoordinatePresentation, at camera: MapCamera) {
        guard presentation.position.fallbackPosition != nil, let fix = foregroundFix,
              CLLocation(latitude: camera.centerCoordinate.latitude, longitude: camera.centerCoordinate.longitude)
                .distance(from: fix.location) <= fix.location.horizontalAccuracy + 1_500 else { return }
        presentation.position = .camera(camera)
    }

    private var distanceOrigin: CLLocationCoordinate2D? {
        if let coordinate = reliableLocationCoordinate { return coordinate }
        if model.workspaceViewportUnverified { return nil }
        return mapCenter ?? model.cameraPosition.coordinateCenter
    }
    private func annotationTitle(_ item: MapItem) -> String {
        switch item { case .single(let value): return value.shortName; case .cluster(let cluster): return "\(cluster.count)" }
    }
    private func annotationAccessibilityTitle(_ item: MapItem) -> String {
        switch item {
        case .single(let value): return value.shortName + ", " + value.category.localizedTitle
        case .cluster(let cluster):
            return String(format: companionText("map.cluster.label", "此区域有 %d 个体验"), cluster.count)
        }
    }

    private func itemIsSelected(_ item: MapItem) -> Bool {
        if case .single(let value) = item { return selectedPlaceID == value.id }
        return false
    }

    private func annotationID(_ item: MapItem) -> String {
        switch item { case .single(let value): return "companion.nearby.pin.\(value.id)"; case .cluster(let cluster): return "companion.nearby.cluster.\(cluster.id)" }
    }
    private func marker(_ item: MapItem) -> some View {
        let selected = itemIsSelected(item)
        return Group {
            switch item {
            case .single(let value): Image(systemName: value.category.symbol)
            case .cluster(let cluster): Text("\(cluster.count)").fontWeight(.semibold)
            }
        }
        .font(.system(size: selected ? 17 : 13, weight: .semibold))
        .monospacedDigit()
        .lineLimit(1).minimumScaleFactor(0.65)
        .foregroundStyle(selected ? CompanionHomeStyle.paper : CompanionHomeStyle.ink)
        .frame(width: selected ? 40 : 30, height: selected ? 40 : 30)
        .background(selected ? CompanionHomeStyle.ink : CompanionHomeStyle.composerSurface, in: Circle())
        .overlay(Circle().strokeBorder(selected ? CompanionHomeStyle.paper : CompanionHomeStyle.accent, lineWidth: selected ? 2 : 1.5))
        .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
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
