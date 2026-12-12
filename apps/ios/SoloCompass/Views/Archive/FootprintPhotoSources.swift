import Photos
import SwiftUI

struct FootprintPhotoSources: View {
    let journal: FootprintJournalIdentity?
    let openSettings: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var recorder = FootprintRecorder.shared
    @State private var albums: [Album] = []

    private struct Album: Identifiable {
        let id: String
        let title: String
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    choice(FootprintText.text("favoriteSource"), symbol: "heart", id: nil)
                }
                if recorder.photosAuthorization == .authorized {
                    Section {
                        if albums.isEmpty {
                            Text(FootprintText.text("noPhotoAlbums")).foregroundStyle(.secondary)
                        }
                        ForEach(albums) { album in
                            choice(album.title, symbol: "photo.on.rectangle.angled", id: album.id)
                        }
                    } header: {
                        Text(FootprintText.text("albumSource"))
                    } footer: {
                        Text(FootprintText.text("photosDetail"))
                    }
                } else {
                    Section {
                        Text(FootprintText.text("albumPermissionDetail")).foregroundStyle(.secondary)
                        Button(FootprintText.text("settings"), action: openSettings)
                    }
                }
            }
            .navigationTitle(FootprintText.text("photoSource"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FootprintText.text("done")) { dismiss() }
                }
            }
            .task(id: recorder.photosAuthorization) {
                albums = loadAlbums()
            }
            .onChange(of: recorder.journalIdentity) { _, current in
                if current != journal { dismiss() }
            }
        }
    }

    private func choice(_ title: String, symbol: String, id: String?) -> some View {
        let selected = recorder.photoAlbumID == id
        return Button {
            guard recorder.journalIdentity == journal else { return }
            recorder.setPhotoAlbum(id)
            dismiss()
        } label: {
            HStack {
                Label(title, systemImage: symbol)
                Spacer()
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func loadAlbums() -> [Album] {
        guard recorder.photosAuthorization == .authorized else { return [] }
        let fetch = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        return (0..<fetch.count).compactMap { index in
            let collection = fetch.object(at: index)
            guard let title = collection.localizedTitle, !title.isEmpty else { return nil }
            return Album(id: collection.localIdentifier, title: title)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}
