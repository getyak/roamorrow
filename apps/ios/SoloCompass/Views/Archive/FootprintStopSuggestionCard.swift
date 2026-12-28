import SwiftUI

@MainActor
struct FootprintStopSuggestionCard: View {
    let entry: FootprintEntry
    var live = false
    let edit: () -> Void
    @State private var recorder = FootprintRecorder.shared
    @State private var suggestion = FootprintStopSuggestion()
    @State private var failed = false
    @State private var resolved = false

    private struct Request: Equatable {
        let id: UUID
        let version: Int64
        let journal: FootprintJournalIdentity?
    }

    private var presented: FootprintStopSuggestion {
        live && recorder.activeStop?.id == entry.id ? recorder.activeStopSuggestion ?? .init() : suggestion
    }

    var body: some View {
        VStack(spacing: 0) {
            if !resolved, let journal = recorder.journalIdentity {
                if let role = presented.privatePlace {
                    card(symbol: role.symbol, question: format("privateQuestion", role.title), confirm: {
                        apply(recorder.setPrivatePlace(role, for: entry, journal: journal))
                    }, journal: journal)
                } else if let stay = presented.possibleLodging(accuracy: entry.accuracy) {
                    card(symbol: "moon.fill", question: format("lodgingQuestion", stay.name), confirm: {
                        apply(recorder.confirmStop(entry, name: stay.name, remember: true,
                                                   suggestedIcon: .lodging, journal: journal))
                    }, journal: journal)
                } else if presented.nightStay != nil {
                    card(symbol: "moon.fill", question: text("nightQuestion"), confirm: nil, journal: journal)
                } else if let place = presented.leadingPlace {
                    let question = entry.displayedMinutes.map { minutes in
                        format("placeDurationQuestion", place.name,
                               Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide)))
                    } ?? format("placeQuestion", place.name)
                    let symbol = place.icon == .lodging ? "bed.double" : (place.isCafe ? "cup.and.saucer" : "mappin")
                    card(symbol: symbol, question: question, confirm: {
                        apply(recorder.confirmStop(entry, name: place.name, remember: true,
                                                   isCafe: place.isCafe, suggestedIcon: place.icon, journal: journal))
                    }, journal: journal)
                } else if !presented.places.isEmpty {
                    card(symbol: "mappin", question: text("severalPlaces"), confirm: nil, journal: journal)
                }
            }
        }
        .task(id: Request(id: entry.id, version: entry.version, journal: recorder.journalIdentity)) {
            resolved = false
            failed = false
            suggestion = .init()
            guard !live, let journal = recorder.journalIdentity else { return }
            let result = await recorder.stopSuggestions(for: entry, journal: journal)
            if !Task.isCancelled { suggestion = result }
        }
    }

    private func card(symbol: String, question: String, confirm: (() -> Void)?,
                      journal: FootprintJournalIdentity) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(question, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { actions(confirm: confirm, journal: journal) }
                VStack(alignment: .leading, spacing: 0) { actions(confirm: confirm, journal: journal) }
            }
            if failed { Text(FootprintText.text("storageError")).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.top, 13)
        .padding(.bottom, 5)
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("footprints.recognition.suggestion")
    }

    @ViewBuilder private func actions(confirm: (() -> Void)?, journal: FootprintJournalIdentity) -> some View {
        if let confirm {
            Button(action: confirm) {
                Text(text("confirm")).fontWeight(.semibold).frame(minHeight: 44)
            }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("footprints.recognition.confirm")
        }
        Button(action: edit) { Text(text("choose")).frame(minHeight: 44) }
            .buttonStyle(.borderless)
        Button {
            recorder.skipStop(entry, journal: journal)
            resolved = true
        } label: {
            Text(text("skip")).frame(minHeight: 44).foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
    }

    private func apply(_ succeeded: Bool) {
        failed = !succeeded
        resolved = succeeded
    }

    private func text(_ key: String) -> String { FootprintText.text("recognition." + key) }

    private func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: text(key), locale: .current, arguments: arguments)
    }
}
