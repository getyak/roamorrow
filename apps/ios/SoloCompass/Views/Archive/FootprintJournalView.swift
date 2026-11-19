import CoreLocation
import MapKit
import Photos
import SwiftUI
import UIKit

enum FootprintText {
    static func text(_ key: String) -> String {
        NSLocalizedString("footprints." + key, comment: "")
    }
}

@MainActor
struct FootprintSession: ViewModifier {
    var ready: Bool
    @Environment(\.scenePhase) private var phase
    @State private var recorder = FootprintRecorder.shared
    @State private var account = EmailAccountService.shared
    @State private var showSetup = false

    func body(content: Content) -> some View {
        content
            .onChange(of: ready, initial: true) { _, _ in update() }
            .onChange(of: phase) { _, _ in update() }
            .onChange(of: account.identity?.userID) { _, _ in update() }
            .sheet(isPresented: $showSetup, onDismiss: { recorder.deferSetup() }) {
                FootprintJournalView()
            }
    }

    private func update() {
        guard ready else { return }
        recorder.refresh(foreground: phase == .active)
        if phase == .active && recorder.scopeNeedsSetup { showSetup = true }
    }
}

@MainActor
struct FootprintJournalView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ExperienceService.self) private var experiences
    @State private var recorder = FootprintRecorder.shared
    @State private var date = Date()
    @State private var entries: [FootprintEntry] = []
    @State private var camera: MapCameraPosition = .automatic
    @State private var centered = false
    @State private var favorites = true
    @State private var cloud = true
    @State private var showConnection = false
    @State private var selectedPhoto: FootprintEntry?
    @State private var namingStop: FootprintEntry?
    @State private var stopName = ""

    private func t(_ key: String) -> String { FootprintText.text(key) }
    private var rows: [FootprintEntry] { entries.filter { $0.kind != .point } }
    private var routeSegments: [[CLLocationCoordinate2D]] {
        var routes: [[CLLocationCoordinate2D]] = []
        var previous: FootprintEntry?
        for entry in entries where entry.kind == .point {
            guard let coordinate = entry.coordinate else { continue }
            if let old = previous, let oldCoordinate = old.coordinate {
                let distance = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
                    .distance(from: CLLocation(latitude: oldCoordinate.latitude, longitude: oldCoordinate.longitude))
                if old.segment != entry.segment || FootprintEntry.startsNewSegment(
                    elapsed: entry.date.timeIntervalSince(old.date), distance: distance
                ) {
                    routes.append([coordinate])
                } else if let last = routes.indices.last {
                    routes[last].append(coordinate)
                }
            } else {
                routes.append([coordinate])
            }
            previous = entry
        }
        return routes
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if recorder.hasStarted {
                        VStack(alignment: .leading, spacing: 7) {
                            Label(status, systemImage: "location.circle.fill")
                                .font(.subheadline.weight(.semibold))
                            if recorder.isEnabled { permissionActions }
                            if recorder.storageFailed { Text(t("storageError")).foregroundStyle(.red) }
                        }
                        dayPicker
                        if entries.contains(where: { $0.coordinate != nil }) { routeMap }
                        if entries.isEmpty {
                            ContentUnavailableView(t("empty"), systemImage: "map", description: Text(t("emptyDetail")))
                        } else {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(rows) { entry in journalRow(entry) }
                            }
                        }
                        settings
                    } else {
                        setup
                    }
                }
                .padding(20)
            }
            .background(.background)
            .navigationTitle(t("title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("done")) { dismiss() }
                }
            }
            .alert(t("nameStop"), isPresented: .init(get: { namingStop != nil }, set: { if !$0 { namingStop = nil } })) {
                TextField(t("placeName"), text: $stopName)
                Button(t("save")) {
                    if let namingStop { recorder.nameStop(namingStop, name: stopName) }
                    namingStop = nil
                }
                Button(t("cancel"), role: .cancel) { namingStop = nil }
            }
            .sheet(isPresented: $showConnection) { FootprintConnectionView() }
            .sheet(item: $selectedPhoto) { photo in
                if let data = photo.preview, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFit().padding()
                        .presentationDetents([.medium, .large])
                }
            }
        }
        .onChange(of: recorder.revision, initial: true) { _, _ in refreshEntries() }
        .onChange(of: date) { _, _ in centered = false; camera = .automatic; refreshEntries() }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 17) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                .font(.system(size: 44, weight: .light)).foregroundStyle(.teal)
                .padding(.vertical, 12)
            Text(t("setupTitle")).font(.largeTitle.bold())
            Text(t("setupDetail")).foregroundStyle(.secondary)
            Toggle(t("favorites"), isOn: $favorites)
            if recorder.hasAccount {
                Toggle(t("cloud"), isOn: $cloud)
                Text(t("cloudDetail")).font(.footnote).foregroundStyle(.secondary)
            } else {
                Text(t("signIn")).font(.footnote).foregroundStyle(.secondary)
            }
            Button {
                recorder.enable(favorites: favorites, cloud: cloud)
            } label: {
                Text(t("enable")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).tint(.teal).controlSize(.large)
            .accessibilityIdentifier("footprints.enable")
            Button(t("later")) { recorder.deferSetup(); dismiss() }
                .frame(maxWidth: .infinity)
        }
    }

    private var status: String {
        guard recorder.isEnabled else { return t("paused") }
        return switch recorder.authorization {
        case .authorizedAlways: t("background")
        case .authorizedWhenInUse: t("foreground")
        default: t("awaiting")
        }
    }

    @ViewBuilder private var permissionActions: some View {
        if recorder.authorization == .authorizedWhenInUse {
            Button(t("always")) { recorder.requestAlways() }
        }
        if recorder.favoritesEnabled && !CompanionPhotoLibrary.canRead(recorder.photosAuthorization) {
            if recorder.photosAuthorization == .notDetermined {
                Button(t("allowPhotos")) { Task { await recorder.requestPhotos() } }
            }
        }
        if recorder.authorization == .denied || recorder.authorization == .restricted ||
            (recorder.favoritesEnabled && [.denied, .limited, .restricted].contains(recorder.photosAuthorization)) ||
            recorder.authorization == .authorizedWhenInUse {
            Button(t("settings")) {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
        }
    }

    private var dayPicker: some View {
        HStack {
            Button {
                date = Calendar.current.date(byAdding: .day, value: -1, to: date) ?? date
            } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }.accessibilityLabel(t("previous"))
            DatePicker(t("day"), selection: $date, in: ...Date(), displayedComponents: .date)
                .labelsHidden()
            Button {
                date = min(Date(), Calendar.current.date(byAdding: .day, value: 1, to: date) ?? date)
            } label: {
                Image(systemName: "chevron.right").frame(width: 44, height: 44)
            }.accessibilityLabel(t("next")).disabled(Calendar.current.isDateInToday(date))
            Spacer()
        }
        .font(.headline).tint(.primary)
    }

    private var routeMap: some View {
        Map(position: $camera) {
            ForEach(Array(routeSegments.filter { $0.count > 1 }.enumerated()), id: \.offset) { _, segment in
                MapPolyline(coordinates: segment).stroke(.teal, lineWidth: 4)
            }
            ForEach(rows) { entry in
                if let coordinate = entry.coordinate {
                    Marker(title(entry), systemImage: entry.kind == .photo ? "heart.fill" : "mappin.circle",
                           coordinate: coordinate).tint(entry.kind == .photo ? .pink : .teal)
                }
            }
            if let point = entries.last(where: { $0.kind == .point }), let coordinate = point.coordinate {
                Marker(t("lastPoint"), systemImage: "location.fill", coordinate: coordinate).tint(.teal)
            }
        }
        .frame(height: 280)
        .clipShape(.rect(cornerRadius: 20))
    }

    private func title(_ entry: FootprintEntry) -> String {
        if entry.kind == .photo { return t("photo") }
        if let label = entry.label { return label }
        if let accuracy = entry.accuracy, accuracy <= 60, let coordinate = entry.coordinate,
           let name = experiences.getExperiences(near: coordinate, radiusKm: 0.06).first?.title {
            return name
        }
        return t("visit")
    }

    private func journalRow(_ entry: FootprintEntry) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: entry.kind == .photo ? "heart.circle" : "mappin.circle")
                .font(.title2).foregroundStyle(.teal).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                if entry.kind == .visit {
                    Button {
                        stopName = entry.label ?? ""
                        namingStop = entry
                    } label: {
                        Label(title(entry), systemImage: "pencil").font(.headline)
                    }.buttonStyle(.plain).accessibilityHint(t("nameStop"))
                } else {
                    Text(title(entry)).font(.headline)
                }
                HStack {
                    Text(entry.date.formatted(date: .omitted, time: .shortened))
                    if let minutes = entry.displayedMinutes {
                        Text(String.localizedStringWithFormat(t("duration"), minutes))
                    }
                    if entry.kind == .photo && entry.coordinate == nil { Text(t("noPhotoLocation")) }
                }.font(.footnote).foregroundStyle(.secondary)
                if let coordinate = entry.coordinate, entry.kind == .visit {
                    Text(verbatim: "\(coordinate.latitude.formatted(.number.precision(.fractionLength(4)))) · \(coordinate.longitude.formatted(.number.precision(.fractionLength(4))))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if let data = entry.preview, let image = UIImage(data: data) {
                    Button { selectedPhoto = entry } label: {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: 108, height: 76).clipShape(.rect(cornerRadius: 10))
                    }.buttonStyle(.plain).accessibilityLabel(t("photo"))
                }
            }
            Spacer()
            if let coordinate = entry.coordinate {
                Button {
                    camera = .region(.init(center: coordinate, latitudinalMeters: 600, longitudinalMeters: 600))
                } label: {
                    Image(systemName: "location").frame(width: 44, height: 44)
                }.accessibilityLabel(t("locate"))
            }
        }
        .padding(.vertical, 11)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !recorder.favoritesEnabled {
                Button(t("allowPhotos")) { Task { await recorder.requestPhotos() } }
            }
            if recorder.hasAccount {
                Toggle(t("cloud"), isOn: .init(get: { recorder.cloudEnabled }, set: { recorder.setCloud($0) }))
                Text(t("cloudDetail")).font(.footnote).foregroundStyle(.secondary)
                if recorder.isSyncing { ProgressView(t("syncing")) }
                if recorder.syncFailed { Text(t("syncError")).font(.footnote).foregroundStyle(.secondary) }
                if let lastSync = recorder.lastSync {
                    Text(t("lastSync") + " " + lastSync.formatted()).font(.footnote).foregroundStyle(.secondary)
                }
                Button(t("agent")) { showConnection = true }
            } else {
                Text(t("signIn")).font(.footnote).foregroundStyle(.secondary)
            }
            if recorder.isEnabled {
                Button(t("pause")) { recorder.pause() }
            } else {
                Button(t("enable")) {
                    recorder.enable(favorites: recorder.favoritesEnabled, cloud: recorder.cloudEnabled)
                }.buttonStyle(.borderedProminent)
            }
        }
        .padding(.top, 6)
    }

    private func refreshEntries() {
        entries = recorder.entries(on: date)
        guard !centered, let coordinates = routeSegments.last ?? entries.last?.coordinate.map({ [$0] }),
              let last = coordinates.last else { return }
        var rect = MKMapRect.null
        for coordinate in coordinates {
            let point = MKMapPoint(coordinate)
            rect = rect.union(.init(x: point.x, y: point.y, width: 1, height: 1))
        }
        if rect.size.width < 500 && rect.size.height < 500 {
            camera = .region(.init(center: last, latitudinalMeters: 1000, longitudinalMeters: 1000))
        } else {
            camera = .rect(rect.insetBy(dx: -800, dy: -800))
        }
        centered = true
    }
}

@MainActor
private struct FootprintConnectionView: View {
    @State private var service = FootprintRecorder.shared
    @State private var raw = false
    @State private var previews = false
    @State private var token: String?
    @State private var message: String?
    @State private var working = false

    private func t(_ key: String) -> String { FootprintText.text(key) }

    var body: some View {
        NavigationStack {
            Form {
                Text(t("agentDetail"))
                Toggle(t("raw"), isOn: $raw)
                Toggle(t("previews"), isOn: $previews)
                if let endpoint = service.endpoint {
                    Text(endpoint.absoluteString).textSelection(.enabled)
                }
                Button(t("issueGrant")) {
                    working = true
                    token = nil
                    Task {
                        defer { working = false }
                        do { token = try await service.issueGrant(raw: raw, previews: previews); message = nil }
                        catch { message = t("connectionError") }
                    }
                }.disabled(working)
                if let token {
                    Text(t("tokenDetail")).font(.footnote)
                    Button(t("copyToken")) {
                        UIPasteboard.general.setItems([["public.utf8-plain-text": token]], options: [
                            .localOnly: true, .expirationDate: Date().addingTimeInterval(300)
                        ])
                    }
                }
                Button(t("revoke"), role: .destructive) {
                    working = true
                    Task {
                        defer { working = false }
                        do { try await service.revokeGrant(); token = nil; message = t("revoked") }
                        catch { message = t("connectionError") }
                    }
                }.disabled(working)
                if let message { Text(message).font(.footnote) }
            }
            .navigationTitle(t("agent"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
