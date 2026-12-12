import SwiftUI
import UIKit

struct FootprintPostcardSheet: View {
    struct Draft: Identifiable {
        let id = UUID()
        let date: Date
        let day: FootprintMapDay
        let snapshot: FootprintJournalSnapshot

        var journal: FootprintJournalIdentity { snapshot.journal }
    }

    let draft: Draft

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var recorder = FootprintRecorder.shared
    @State private var title = ""
    @State private var note = ""
    @State private var stopIDs: Set<UUID> = []
    @State private var includeRoute = false
    @State private var includeBasemap = false
    @State private var selectedPhoto: FootprintEntry?
    @State private var photoPreview: PhotoPreview?
    @State private var mapPreview: MapPreview?
    @State private var rendered: Rendered?
    @State private var isSharing = false

    private struct PhotoLoadKey: Equatable {
        let id: UUID?
        let revision: UInt64
    }

    private struct PhotoPreview {
        let key: PhotoLoadKey
        let image: UIImage?
    }

    private var photoLoadKey: PhotoLoadKey {
        PhotoLoadKey(id: selectedPhoto?.id, revision: recorder.photoAccessRevision)
    }

    private struct MapPreview {
        let viewport: FootprintPostcardViewport
        let features: [FootprintPostcardMapFeature]
    }

    private struct RenderKey: Equatable {
        let title: String
        let note: String
        let stopIDs: Set<UUID>
        let routes: Bool
        let photoID: UUID?
        let photoRevision: UInt64
        let basemap: Bool
        let mapLoaded: Bool
        let privacy: FootprintPostcardPrivacy?
    }

    private struct Rendered {
        let key: RenderKey
        let image: UIImage?
    }

    private func t(_ key: String) -> String { FootprintText.text("postcard." + key) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    preview
                    VStack(spacing: 0) {
                        TextField(t("headline"), text: $title)
                            .font(.system(.headline, design: .serif))
                            .accessibilityIdentifier("footprints.postcard.headline")
                            .padding(12)
                        Divider().padding(.horizontal, 12)
                        TextField(t("caption"), text: $note, axis: .vertical)
                            .font(.subheadline)
                            .lineLimit(1...3)
                            .padding(12)
                    }
                    .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 13))
                    stops
                    routeControls
                    photoPicker
                }
                .padding(20)
                .frame(maxWidth: 470)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(CompanionHomeStyle.paper.ignoresSafeArea())
            .toolbarBackground(CompanionHomeStyle.paper, for: .navigationBar)
            .navigationTitle(t("title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FootprintText.text("done")) { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) { shareBar }
        }
        .tint(CompanionHomeStyle.accent)
        .presentationDetents([.large])
        .task { _ = recorder.reloadPostcardPrivacy(for: draft.journal) }
        .task(id: photoLoadKey) { await loadPhoto() }
        .task(id: requestedViewport) { await loadMap() }
        .task(id: renderKey) { renderPreview() }
        .onChange(of: recorder.journalSnapshot) { _, snapshot in
            if snapshot != draft.snapshot {
                isSharing = false
                dismiss()
            }
        }
        .onChange(of: photoLoadKey) { _, _ in
            if selectedPhoto != nil { isSharing = false }
        }
        .onChange(of: privacy) { _, _ in
            isSharing = false
            stopIDs.formIntersection(selectableStops.map(\.id))
            if let selectedPhoto, !photos.contains(where: { $0.id == selectedPhoto.id }) {
                self.selectedPhoto = nil
                photoPreview = nil
            }
        }
        .sheet(isPresented: $isSharing) {
            if let image = currentImage {
                SystemShareActivityView(items: [image])
            }
        }
    }

    private var preview: some View {
        ZStack {
            Rectangle().fill(FootprintPostcard.paper)
            if let image = currentImage {
                Image(uiImage: image).resizable()
                    .accessibilityLabel(t("preview"))
                    .privacySensitive()
            } else if privacy == nil {
                Text(t("privacyUnavailable")).padding()
            } else if rendered?.key != renderKey {
                ProgressView().tint(FootprintPostcard.ink)
            } else {
                Text(NSLocalizedString("share.renderFailed", comment: "")).padding()
            }
        }
        .foregroundStyle(FootprintPostcard.ink)
        .multilineTextAlignment(.center)
        .aspectRatio(4.0 / 5, contentMode: .fit)
        .clipShape(.rect(cornerRadius: 4))
        .shadow(color: .black.opacity(0.13), radius: 10, y: 6)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("footprints.postcard.preview")
    }

    private var stops: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(t("stops")).font(.system(.headline, design: .serif))
                Spacer(minLength: 4)
                Text("\(stopIDs.count)/3")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .fixedSize()
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ForEach(selectableStops) { stop in
                let selected = stopIDs.contains(stop.id)
                Button {
                    if selected { stopIDs.remove(stop.id) } else { stopIDs.insert(stop.id) }
                } label: {
                    HStack {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected ? CompanionHomeStyle.accent : .secondary)
                            .accessibilityHidden(true)
                        let layout = typeSize >= .xxLarge
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                            : AnyLayout(HStackLayout(spacing: 8))
                        layout {
                            Text(FootprintText.title(stop))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .foregroundStyle(CompanionHomeStyle.ink)
                            Text(FootprintText.timeLabel(stop))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        }
                        .multilineTextAlignment(.leading)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(!selected && stopIDs.count >= 3)
            }
            if privacy != nil {
                Text(t(draft.day.stops.isEmpty ? "noStops" : "privatePlaces"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 13))
    }

    private var routeControls: some View {
        let content = content
        return VStack(alignment: .leading, spacing: 8) {
            Toggle(t("route"), isOn: $includeRoute)
                .disabled(content.stops.count < 2 || draft.day.routes.isEmpty)
                .accessibilityIdentifier("footprints.postcard.includeRoute")
            Text(t("routeHelp")).font(.footnote).foregroundStyle(.secondary)
            if includeRoute && content.stops.count >= 2 && content.routes.isEmpty {
                Text(t("routeUnavailable")).font(.footnote).foregroundStyle(.secondary)
            }
            Toggle(t("basemap"), isOn: $includeBasemap)
                .disabled(content.viewport == nil)
                .accessibilityIdentifier("footprints.postcard.includeBasemap")
            Text(t("basemapHelp")).font(.footnote).foregroundStyle(.secondary)
            if let requestedViewport {
                if mapPreview?.viewport != requestedViewport {
                    ProgressView().accessibilityLabel(t("loadingMap"))
                } else if mapPreview?.features.isEmpty == true {
                    Text(t("mapUnavailable")).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 13))
    }

    @ViewBuilder private var photoPicker: some View {
        if !photos.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Text(t("photo")).font(.system(.headline, design: .serif))
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 9) {
                        ForEach(photos) { photo in
                            let selected = selectedPhoto?.id == photo.id
                            Button {
                                selectedPhoto = selected ? nil : photo
                            } label: {
                                FootprintPhotoImage(entry: photo, isThumbnail: true)
                                    .frame(width: 66, height: 57)
                                    .clipShape(.rect(cornerRadius: 6))
                                    .overlay(alignment: .topTrailing) {
                                        if selected {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(.white, FootprintStyle.accent)
                                                .padding(3)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(photo.date.formatted(.dateTime.hour().minute().second()))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }
                .accessibilityIdentifier("footprints.postcard.photo")
                if selectedPhoto != nil, photoPreview?.key == photoLoadKey, photoPreview?.image == nil {
                    Text(t("photoUnavailable")).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var shareBar: some View {
        VStack(spacing: 5) {
            Button {
                guard canUseDraft, recorder.reloadPostcardPrivacy(for: draft.journal) != nil, canShare else { return }
                isSharing = true
            } label: {
                Label(t("share"), systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("footprints.postcard.share")
            .disabled(!canShare)
            Text(t("shareHelp"))
                .font(.caption)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(CompanionHomeStyle.paper)
        .overlay(alignment: .top) {
            Rectangle().fill(CompanionHomeStyle.line).frame(height: 1)
        }
    }

    private var canUseDraft: Bool {
        recorder.journalSnapshot == draft.snapshot
    }

    private var privacy: FootprintPostcardPrivacy? { canUseDraft ? recorder.postcardPrivacy(for: draft.journal) : nil }
    private var selectableStops: [FootprintEntry] { privacy?.shareableEntries(draft.day.stops) ?? [] }
    private var photos: [FootprintEntry] {
        privacy?.shareableEntries(draft.day.rows).filter { $0.kind == .photo } ?? []
    }

    private var canShare: Bool {
        currentImage != nil && !loadingAssets && (displayedPhoto != nil || selectableStops.contains { stopIDs.contains($0.id) })
    }

    private var loadingAssets: Bool {
        if selectedPhoto != nil, photoPreview?.key != photoLoadKey { return true }
        if let requestedViewport, mapPreview?.viewport != requestedViewport { return true }
        return false
    }

    private var content: FootprintPostcardContent {
        FootprintPostcardContent(day: draft.day, stopIDs: stopIDs, includesRoute: includeRoute, privacy: privacy)
    }

    private var requestedViewport: FootprintPostcardViewport? { includeBasemap ? content.viewport : nil }

    private var displayedMap: [FootprintPostcardMapFeature] {
        guard let requestedViewport, let mapPreview, mapPreview.viewport == requestedViewport else { return [] }
        return mapPreview.features
    }

    private var displayedPhoto: UIImage? {
        guard let selectedPhoto, let photoPreview, photoPreview.key == photoLoadKey,
              photos.contains(where: { $0.id == selectedPhoto.id }) else { return nil }
        return photoPreview.image
    }

    private var renderKey: RenderKey {
        .init(title: title, note: note, stopIDs: stopIDs, routes: includeRoute,
              photoID: displayedPhoto == nil ? nil : selectedPhoto?.id, photoRevision: recorder.photoAccessRevision,
              basemap: includeBasemap,
              mapLoaded: !displayedMap.isEmpty, privacy: privacy)
    }

    private var currentImage: UIImage? {
        guard rendered?.key == renderKey, privacy != nil else { return nil }
        return rendered?.image
    }

    private func renderPreview() {
        guard privacy != nil else {
            rendered = nil
            return
        }
        let key = renderKey
        let headline = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(42))
        let caption = String(note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(85))
        let selectedContent = content
        let cities = Set(selectedContent.stops.compactMap(\.city))
        let defaultHeadline = cities.count == 1 ? cities.first ?? t("defaultHeadline") : t("defaultHeadline")
        let card = FootprintPostcard(title: headline.isEmpty ? defaultHeadline : headline,
                                     dateLabel: draft.date.formatted(date: .abbreviated, time: .omitted),
                                     note: caption, content: selectedContent, photo: displayedPhoto, basemap: displayedMap)
        let image = card.image()
        rendered = .init(key: key, image: image)
    }

    private func loadPhoto() async {
        guard let selectedPhoto, photos.contains(where: { $0.id == selectedPhoto.id }) else { return }
        let key = photoLoadKey
        let bytes = await recorder.photoPreview(for: selectedPhoto)
        guard !Task.isCancelled, canUseDraft, photoLoadKey == key,
              photos.contains(where: { $0.id == selectedPhoto.id }) else { return }
        photoPreview = .init(key: key, image: bytes.flatMap { UIImage(data: $0) })
    }

    private func loadMap() async {
        guard let requestedViewport else {
            mapPreview = nil
            return
        }
        // Coalesce rapid selection changes before sending public tile requests.
        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        guard self.requestedViewport == requestedViewport else { return }
        let features = (try? await FootprintPostcardTiles.load(for: requestedViewport)) ?? []
        guard !Task.isCancelled, canUseDraft, self.requestedViewport == requestedViewport else { return }
        mapPreview = .init(viewport: requestedViewport, features: features)
    }
}
