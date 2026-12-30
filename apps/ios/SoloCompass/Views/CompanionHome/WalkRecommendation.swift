import SwiftUI

/// This is the complete export format. No journal ID, time, track, visit count,
/// photograph, provider identifier or author is part of an exported walk.
struct WalkRecommendation: Codable, Equatable {
    let v: Int
    let stops: [String]
    let note: String

    static func draft(stops: [String], note: String) -> Self? {
        let names = stops.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...6).contains(names.count), Set(names.map { $0.lowercased() }).count == names.count,
              names.allSatisfy({ !$0.isEmpty && $0.utf16.count <= 90 && !$0.contains(where: \.isNewline) }),
              text.utf16.count <= 240 else { return nil }
        return Self(v: 1, stops: names, note: text)
    }

    var link: URL? {
        guard let data = try? JSONEncoder().encode(self), data.count <= 2400 else { return nil }
        let fragment = data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return URL(string: "https://roamorrow.com/walk.html#" + fragment)
    }

    static func candidates(_ entries: [FootprintEntry], privacy: FootprintPostcardPrivacy?,
                           memory: FootprintStopMemory?) -> [FootprintEntry] {
        guard let privacy, let memory else { return [] }
        return privacy.shareableEntries(entries).filter { entry in
            guard entry.kind == .visit, entry.deleted != true, entry.coordinate != nil,
                  !memory.protects(entry), !memory.skipped.contains(entry.id),
                  entry.nightStay == nil, let minutes = entry.displayedMinutes, minutes < 240,
                  ![.home, .work, .lodging].contains(entry.stopIcon ?? entry.suggestedStopIcon ?? .pin),
                  let name = entry.label?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, name.utf16.count <= 90 else { return false }
            return true
        }
    }
}

struct WalkRecommendationEditor: View {
    let page: AtlasDay
    let initial: UUID?
    let journal: FootprintJournalSnapshot
    @State private var selected: [UUID] = []
    @State private var names: [UUID: String] = [:]
    @State private var note = ""
    @State private var preview: WalkRecommendation?
    @State private var confirmed = false
    @Environment(\.dismiss) private var dismiss
    private var recorder: FootprintRecorder { .shared }
    private func t(_ key: String) -> String { FootprintText.text("walk." + key) }

    private var choices: [FootprintEntry] {
        recorder.walkCandidates(page.story.markers.compactMap { $0.uncertain ? nil : $0.visit }, journal: journal)
    }
    private var draft: WalkRecommendation? {
        let options = choices
        let labels = selected.compactMap { id in
            options.first { $0.id == id }.flatMap { names[id] ?? $0.label }
        }
        guard labels.count == selected.count else { return nil }
        return WalkRecommendation.draft(stops: labels, note: note)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let preview, preview == draft {
                    Section(t("preview")) {
                        ForEach(Array(preview.stops.enumerated()), id: \.offset) { index, name in
                            Text(verbatim: "\(index + 1)   \(name)")
                        }
                        if !preview.note.isEmpty { Text(preview.note) }
                    }
                    Section {
                        Toggle(t("confirm"), isOn: $confirmed)
                        if confirmed, let url = preview.link {
                            ShareLink(item: url) { Label(t("share"), systemImage: "square.and.arrow.up") }
                        }
                    } footer: { Text(t("visibility")) }
                    Button(t("edit")) { self.preview = nil; confirmed = false }
                } else {
                    Section {
                        ForEach(choices) { entry in
                            Button {
                                if let index = selected.firstIndex(of: entry.id) { selected.remove(at: index) }
                                else if selected.count < 6 { selected.append(entry.id) }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(entry.label ?? "")
                                        Text(entry.date.formatted()).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if let index = selected.firstIndex(of: entry.id) {
                                        Text(verbatim: String(index + 1)).bold()
                                    }
                                }
                            }
                        }
                    } header: { Text(t("choose")) } footer: {
                        Text(choices.count < 2 ? t("insufficient") : t("noTrack"))
                    }
                    if !selected.isEmpty {
                        Section {
                            ForEach(selected, id: \.self) { id in
                                if let original = choices.first(where: { $0.id == id })?.label {
                                    TextField(original, text: Binding(
                                        get: { names[id] ?? original }, set: { names[id] = $0 }
                                    ))
                                }
                            }
                        } header: { Text(t("names")) } footer: { Text(t("branch")) }
                    }
                    Section {
                        TextField(t("note"), text: $note, axis: .vertical).lineLimit(2...5)
                        Text(verbatim: "\(note.utf16.count)/240").font(.caption).foregroundStyle(.secondary)
                    }
                    Button(t("preview")) { preview = draft; confirmed = false }
                        .disabled(draft?.link == nil)
                }
            }
            .navigationTitle(t("share")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(NSLocalizedString("common.close", comment: "")) { dismiss() }
                }
            }
        }
        .onAppear {
            if let initial, selected.isEmpty, choices.contains(where: { $0.id == initial }) { selected = [initial] }
        }
        .onChange(of: recorder.journalSnapshot) { _, value in if journal != value { dismiss() } }
        .onChange(of: choices) { _, available in
            let ids = Set(available.map(\.id))
            selected.removeAll { !ids.contains($0) }
            if draft != preview { preview = nil; confirmed = false }
        }
    }
}
