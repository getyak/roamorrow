import SwiftUI

/// Standalone, offline preview of the SAME Studio views used by SoloCompassApp.
/// Travel/account dependencies are explicitly unavailable, never simulated.
@main struct StudioPreviewApp: App {
    @State private var showMap = false

    var body: some Scene {
        WindowGroup {
            StudioHomeView(onOpenMap: { showMap = true })
                .fullScreenCover(isPresented: $showMap) {
                    NavigationStack {
                        ContentUnavailableView("studio.preview.map", systemImage: "map",
                                               description: Text("studio.preview.boundary"))
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("studio.back") { showMap = false }
                                }
                            }
                    }
                }
        }
    }
}

struct MeSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ContentUnavailableView("studio.preview.account", systemImage: "person.crop.circle", description: Text("studio.preview.boundary"))
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("studio.done") { dismiss() } } }
        }
    }
}
