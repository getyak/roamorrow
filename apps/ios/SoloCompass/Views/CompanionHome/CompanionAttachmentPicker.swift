import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation

@MainActor
struct CompanionAttachmentPicker: View {
    let store: CompanionHomeStore
    let onRecord: () -> Void
    @Environment(ExperienceService.self) private var experiences
    @Environment(UserPreferences.self) private var preferences
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var library = CompanionPhotoLibrary()
    @State private var photo: PhotosPickerItem?
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var showCamera = false
    @State private var tripImport: ImportPresentation?
    @State private var didImportTrip = false
    @State private var places = false
    @State private var favorites = false
    @State private var search = ""
    @State private var importing = false
    @State private var importTask: Task<Void, Never>?
    @State private var error: String?
    @State private var importID = UUID()

    private struct ImportPresentation: Identifiable {
        let id = UUID()
        let workspace: TripWorkspace
    }

    var body: some View {
        NavigationStack {
            actions
                .navigationTitle(companionText("companion.media.add", "添加内容"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(companionText("companion.cancel", "取消")) { dismiss() }
                    }
                }
                .navigationDestination(isPresented: $places) {
                    placeList
                        .navigationTitle(companionText("companion.media.choosePlace", "选择地点"))
                        .navigationBarTitleDisplayMode(.inline)
                }
        }
        .safeAreaInset(edge: .bottom) {
            if importing {
                HStack {
                    ProgressView()
                    Text(companionText("companion.media.importing", "正在准备原件…")).font(.subheadline)
                    Spacer()
                    Button(companionText("companion.cancel", "取消")) { importTask?.cancel(); importing = false }
                }.padding().background(.regularMaterial)
            } else if let error {
                HStack(spacing: 8) {
                    Text(error).font(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    CompanionIconButton(symbol: "xmark", label: companionText("companion.dismiss_notice", "关闭提示")) {
                        self.error = nil
                    }
                }
                .foregroundStyle(CompanionHomeStyle.issue)
                .padding(.leading, 16).padding(.vertical, 6)
                .background(CompanionHomeStyle.composerSurface)
            }
        }
        .onChange(of: places) { _, _ in error = nil }
        .sheet(item: $tripImport, onDismiss: {
            if didImportTrip { dismiss() }
        }) { target in
            TripImportView(workspace: target.workspace, onSaved: { _ in didImportTrip = true })
        }
        .photosPicker(isPresented: $showPhotos, selection: $photo, matching: .images)
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls): if let url = urls.first { prepare { try await CompanionMediaPreparation.file(url) } }
            case .failure: error = companionText("companion.media.importFailed", "未能读取这个文件，草稿仍在。可以重新选择。")
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                showCamera = false
                guard let data = image?.jpegData(compressionQuality: 0.9) else { return }
                prepare { try await CompanionMediaPreparation.image(data) }
            }.ignoresSafeArea()
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            prepare {
                guard let bytes = try await item.loadTransferable(type: Data.self) else { throw CompanionMediaPreparation.Failure.invalidFile }
                return try await CompanionMediaPreparation.image(bytes)
            }
        }
        .onChange(of: showPhotos) { _, presented in if !presented { library.refresh() } }
        .onAppear { library.refresh() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { library.refresh() } }
        .onDisappear { importTask?.cancel() }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(470), .large])
        .presentationDragIndicator(.visible)
    }

    private var actions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                CompanionRecentPhotos(library: library, importing: importing, onChoose: { asset in
                    prepare { try await CompanionMediaPreparation.image(CompanionPhotoLibrary.original(asset)) }
                }, onAllPhotos: { showPhotos = true })
                LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 220 : 88), spacing: 12)], spacing: 12) {
                action("photo", "companion.media.photos", "照片") { showPhotos = true }
                action("camera", "companion.media.camera", "拍照") {
                    Task {
                        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                            error = companionText("companion.media.cameraUnavailable", "当前设备没有可用相机，可以从照片中选择。")
                            return
                        }
                        let permitted = await AVCaptureDevice.requestAccess(for: .video)
                        if permitted { showCamera = true }
                        else { error = companionText("companion.media.cameraDenied", "未开启相机权限，仍可从照片中选择。") }
                    }
                }
                action("mic", "companion.media.voice", "语音消息") {
                    guard store.canStartRecording else { error = companionText("companion.media.recordLimit", "请先移除一份附件，或导出本机媒体后再录音。" ); return }
                    dismiss(); onRecord()
                }
                action("doc", "companion.media.files", "文件或已有音频") { showFiles = true }
                action("doc.text", "trip.import.action", "导入行程") {
                    do {
                        tripImport = .init(workspace: try TripWorkspace.open(scope: TripWorkspace.currentScope))
                    } catch {
                        self.error = tripText("import.openError", "Couldn’t open your itineraries.")
                    }
                }
                action("mappin.and.ellipse", "companion.media.place", "地点") { places = true }
                }
                Text(companionText("companion.media.localHint", "原件保存在本机。发送后仅提供可识别文字、转写或所选地点资料；未提取的画面和文件内容不会被读取。"))
                    .font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk).padding(.top, 2)
            }.padding(.horizontal, 20).padding(.bottom, 20)
        }.background(CompanionHomeStyle.paper)
    }
    private func action(_ icon: String, _ key: String, _ title: String, perform: @escaping () -> Void) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(HStackLayout(spacing: 14))
            : AnyLayout(VStackLayout(spacing: 9))
        return Button(action: perform) {
            layout {
                Image(systemName: icon).font(.system(size: 22, weight: .regular))
                    .frame(width: 54, height: 48)
                    .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: 16))
                    .accessibilityHidden(true)
                Text(companionText(key, title)).font(.subheadline)
                    .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(CompanionHomeStyle.ink)
            .frame(maxWidth: .infinity, minHeight: typeSize.isAccessibilitySize ? 56 : 82,
                   alignment: typeSize.isAccessibilitySize ? .leading : .top)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(importing).accessibilityIdentifier(key)
    }
    private var matchingPlaces: [Experience] {
        let candidates = favorites ? experiences.allExperiences : experiences.filteredExperiences
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return candidates.filter { place in
            guard place.coordinate != nil else { return false }
            let inScope = favorites ? preferences.favoritedExperiences.contains(place.id)
                : CompanionMediaPlaceScope.includes(place, cityCode: store.selectedSearchArea?.cityCode)
            guard inScope else { return false }
            return term.isEmpty || place.shortName.localizedStandardContains(term)
                || place.location.placeNameLocal?.localizedStandardContains(term) == true
                || place.location.addressHint?.localizedStandardContains(term) == true
                || place.id.localizedCaseInsensitiveContains(term)
        }
    }
    private var placeList: some View {
        let results = matchingPlaces
        return List {
            if !favorites, let area = store.selectedSearchArea { Text(area.name).font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk) }
            Toggle(companionText("companion.media.favoritesOnly", "只看收藏"), isOn: $favorites)
            ForEach(results) { place in
                Button {
                    guard let coordinate = place.coordinate else { return }
                    let media = CompanionMediaAttachment(kind: .place, name: place.shortName, mimeType: "application/x-roamorrow-place",
                        place: .init(experienceID: place.id, name: place.shortName,
                                     latitude: coordinate.latitude, longitude: coordinate.longitude))
                    if store.stageAttachment(media) { dismiss() }
                    else { error = store.errorMessage }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "mappin.and.ellipse").accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(place.shortName).font(.body.weight(.medium))
                            if let hint = place.location.addressHint, !hint.isEmpty {
                                Text(hint).font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
                                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "plus").accessibilityHidden(true)
                    }
                    .multilineTextAlignment(.leading)
                    .padding(.vertical, 6)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }.accessibilityIdentifier("companion.media.pickPlace.\(place.id)")
            }
            if results.isEmpty {
                if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(companionText("companion.media.noPlaces", "这里暂时没有地点，可切换城市或关闭收藏筛选。"))
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                } else {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(CompanionHomeStyle.paper)
        .searchable(text: $search, prompt: companionText("companion.media.placeSearch", "搜索当前范围的地点"))
    }
    private func prepare(_ operation: @escaping () async throws -> CompanionMediaAttachment) {
        importTask?.cancel(); importing = true; error = nil
        let currentImport = UUID()
        importID = currentImport
        importTask = Task {
            defer { if importID == currentImport { importing = false } }
            do {
                let attachment = try await operation()
                try Task.checkCancellation()
                if store.stageAttachment(attachment) { dismiss() }
                else { error = store.errorMessage }
            } catch {
                if !Task.isCancelled { self.error = companionText("companion.media.importFailed", "未能读取这个文件，草稿仍在。可以重新选择。") }
            }
        }
    }
}

@MainActor
enum CompanionMediaPlaceScope {
    static func includes(_ experience: Experience, cityCode: String?) -> Bool {
        guard let cityCode else { return true }
        return MapViewModel.cityCodeMatches(experience.location.cityCode, selected: cityCode)
    }
}
