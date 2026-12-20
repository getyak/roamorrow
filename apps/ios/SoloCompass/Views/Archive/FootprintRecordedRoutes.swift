import SwiftUI

struct FootprintRecordedRoutes: View {
    let routes: [[FootprintEntry]]
    let journal: FootprintJournalIdentity?
    @Environment(\.dismiss) private var dismiss
    @State private var recorder = FootprintRecorder.shared
    @State private var removal: FootprintRemoval?
    @State private var removed: Set<UUID> = []

    var body: some View {
        NavigationStack {
            List {
                ForEach(routes.indices.reversed(), id: \.self) { index in
                    let points = routes[index].filter { !removed.contains($0.id) }
                    if let first = points.first, let last = points.last {
                        NavigationLink {
                            route(points)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(window(from: first, to: last)).font(.headline)
                                Text(pointCount(points.count)).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle(FootprintText.text("recordedRoutes"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FootprintText.text("done")) { dismiss() }
                }
            }
        }
        .footprintRemovalAlert($removal) { removed.formUnion($0.ids) }
        .onChange(of: recorder.journalIdentity) { _, current in
            if current != journal { dismiss() }
        }
    }

    private func route(_ points: [FootprintEntry]) -> some View {
        let remaining = points.filter { !removed.contains($0.id) }
        return List {
            if remaining.isEmpty {
                Text(FootprintText.text("filterEmpty")).foregroundStyle(.secondary)
            } else {
                if let journal {
                    Section {
                        let target = FootprintRemoval(ids: remaining.map(\.id), kind: .point, journal: journal, isRoute: true)
                        Button(target.title, role: .destructive) { removal = target }
                            .accessibilityIdentifier("footprints.removeRecordedRoute")
                    }
                }
                Section(pointCount(remaining.count)) {
                    ForEach(remaining) { point in
                        HStack {
                            Text(point.date.formatted(date: .omitted, time: .standard)).monospacedDigit()
                            Spacer()
                            if let journal {
                                Menu {
                                    let target = FootprintRemoval(ids: [point.id], kind: .point, journal: journal)
                                    Button(target.title, role: .destructive) { removal = target }
                                } label: {
                                    Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
                                }
                                .accessibilityLabel(FootprintText.text("entryActions"))
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(FootprintText.text("recordedRoutes"))
    }

    private func pointCount(_ count: Int) -> String {
        String.localizedStringWithFormat(FootprintText.text("pointCount"), count)
    }

    private func window(from first: FootprintEntry, to last: FootprintEntry) -> String {
        let start = first.date.formatted(date: .omitted, time: .shortened)
        return first.id == last.id ? start : String.localizedStringWithFormat(
            FootprintText.text("timeRange"), start, last.date.formatted(date: .omitted, time: .shortened)
        )
    }
}
