import SwiftUI

struct TripAgentPlannerView: View {
    let workspace: TripWorkspace
    let sourceCity: String?
    let onSaved: (TripRecord) -> Void

    @Environment(AIService.self) private var aiService
    @Environment(ExperienceService.self) private var catalog
    @Environment(UserPreferences.self) private var preferences
    @Environment(\.dismiss) private var dismiss
    @State private var destinations: [TripPlannerDestination] = []
    @State private var destinationID = ""
    @State private var scenario: TripAgentScenario
    @State private var start = Date()
    @State private var dayCount: Int
    @State private var addsSecondCity = false
    @State private var secondDestinationID = ""
    @State private var secondDayCount = 1
    @State private var interest: ExperienceCategory?
    @State private var idea = ""
    @FocusState private var writingIdea: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    private var input: TripAgentPlanner.Idea { .init(idea) }
    @State private var draft: TripProposal?
    @State private var draftName = ""
    @State private var error: String?
    @State private var generation: Task<Void, Never>?
    @State private var didSave = false

    init(workspace: TripWorkspace, sourceCity: String?, scenario: TripAgentScenario, onSaved: @escaping (TripRecord) -> Void) {
        self.workspace = workspace
        self.sourceCity = sourceCity
        self.onSaved = onSaved
        _scenario = State(initialValue: scenario)
        _dayCount = State(initialValue: scenario.defaultDayCount)
    }

    private var destination: TripPlannerDestination? { destinations.first { $0.id == destinationID } }
    private var secondDestination: TripPlannerDestination? { destinations.first { $0.id == secondDestinationID } }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = destination?.timeZone ?? .current
        return calendar
    }

    var body: some View {
        NavigationStack {
            Group {
                if let draft {
                    TripProposalReview(proposal: draft, prior: nil, title: tripText("agent.preview", "Review your draft"),
                                       editableName: $draftName) {
                        guard let named = draft.renamedForReview(draftName) else { return }
                        save(named)
                    }
                } else {
                    form
                }
            }
            .navigationTitle(draft == nil ? tripText("agent.name", "Roamorrow Agent") : tripText("agent.preview", "Review your draft"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(draft == nil ? tripText("close", "Close") : tripText("back", "Back")) {
                        if draft != nil {
                            draft = nil
                        } else {
                            generation?.cancel()
                            dismiss()
                        }
                    }
                }
            }
            .task {
                let mapCity = sourceCity ?? preferences.lastSelectedCity
                destinations = TripAgentPlanner.destinations(in: catalog, selectedCity: mapCity)
                let nearby = TripAgentPlanner.nearbyDestination(
                    in: destinations, origin: TripAgentPlanner.coarseOrigin(from: .shared)
                )
                let selected = mapCity.map(TripAgentPlanner.cityKey).flatMap { key in destinations.first { $0.id == key }?.id }
                destinationID = (scenario == .nearby ? nearby : nil) ?? selected ?? nearby ?? ""
                resetDate()
            }
            .onChange(of: destinationID) { _, new in
                if new == secondDestinationID { secondDestinationID = "" }
                resetDate()
                error = nil
            }
            .onChange(of: scenario) { _, new in
                dayCount = new.defaultDayCount
                resetDate()
                error = nil
            }
            .onChange(of: start) { _, _ in error = nil }
            .onChange(of: dayCount) { _, _ in error = nil }
            .onChange(of: addsSecondCity) { _, _ in error = nil }
            .onChange(of: secondDestinationID) { _, _ in error = nil }
            .onChange(of: secondDayCount) { _, _ in error = nil }
            .onChange(of: interest) { _, _ in error = nil }
            .onChange(of: idea) { _, _ in error = nil }
            .onChange(of: TripWorkspace.currentScope) { _, _ in
                generation?.cancel()
                idea = ""
                dismiss()
            }
            .onDisappear { generation?.cancel() }
            .alert(tripText("error.save", "Couldn’t save"), isPresented: Binding(
                get: { draft != nil && error != nil }, set: { if !$0 { error = nil } }
            )) {
                Button(tripText("done", "Done")) { error = nil }
            } message: { Text(error ?? "") }
        }
    }

    private var scenarioMenu: some View {
        Menu {
            Picker(tripText("agent.scenario", "Trip style"), selection: $scenario) {
                ForEach(TripAgentScenario.allCases) { value in
                    Label(value.title, systemImage: value.symbol).tag(value)
                }
            }
        } label: {
            HStack(spacing: 10) {
                Text(scenario.title)
                    .font(.system(.title, design: .serif, weight: .semibold))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.down")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tripText("agent.scenario", "Trip style"))
        .accessibilityValue(scenario.title)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("trip.agent.scenario")
        .disabled(generation != nil)
    }

    private func menuRow<Selection: Hashable, Choices: View>(
        _ title: String, selection: Binding<Selection>, identifier: String, @ViewBuilder choices: () -> Choices
    ) -> some View {
        let menu = Picker(title, selection: selection, content: choices)
            .labelsHidden()
            .accessibilityLabel(title)
            .accessibilityIdentifier(identifier)
            .frame(minHeight: 44)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text(title).fixedSize().accessibilityHidden(true)
                Spacer(minLength: 0)
                menu.fixedSize()
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(title).accessibilityHidden(true)
                menu
            }
            .padding(.vertical, 6)
        }
    }

    private var ideaField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "pencil.line")
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .accessibilityHidden(true)
                let prompt = tripText("agent.idea", "What sounds good? (optional)")
                TextField(prompt, text: $idea, prompt: Text(prompt).foregroundColor(CompanionHomeStyle.secondaryInk),
                          axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .frame(minHeight: 44)
                    .focused($writingIdea)
                    .accessibilityIdentifier("trip.agent.idea")
                if writingIdea {
                    Button { writingIdea = false } label: {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title3).frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tripText("done", "Done"))
                    .accessibilityIdentifier("trip.agent.idea.done")
                }
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(CompanionHomeStyle.accent.opacity(writingIdea ? 0.75 : 0.22)).frame(height: 1)
            }
            if input.tooLong {
                Text(tripText("agent.ideaLimit", "Shorten your idea to 200 characters or fewer."))
                    .font(.footnote).foregroundStyle(CompanionHomeStyle.issue)
                    .accessibilityIdentifier("trip.agent.ideaLimit")
            } else if writingIdea || input.text != nil {
                Text(tripText("agent.ideaHint", "Drafting sends this idea to your companion for stops, timing and a title. Leave out private details."))
                    .font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("trip.agent.ideaHint")
            }
        }
        .disabled(generation != nil)
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    scenarioMenu
                    ideaField
                }

                VStack(alignment: .leading, spacing: 0) {
                    menuRow(tripText("agent.city", "City"), selection: $destinationID, identifier: "trip.agent.city") {
                        Text(tripText("agent.chooseCity", "Choose a city")).tag("")
                        ForEach(destinations) { city in Text(city.name).tag(city.id) }
                    }
                    Divider()
                    DatePicker(tripText("agent.start", "Start date"), selection: $start,
                               in: calendar.startOfDay(for: Date())..., displayedComponents: .date)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("trip.agent.start")
                    Divider()
                    menuRow(addsSecondCity ? tripText("agent.firstLength", "Days in first city") : tripText("agent.length", "Number of days"),
                            selection: $dayCount, identifier: "trip.agent.length") {
                        ForEach(1...7, id: \.self) { value in Text(value, format: .number).tag(value) }
                    }
                    Divider()
                    menuRow(tripText("agent.interest", "Focus"), selection: $interest, identifier: "trip.agent.interest") {
                        Text(tripText("agent.anyInterest", "Any")).tag(nil as ExperienceCategory?)
                        ForEach(ExperienceCategory.allCases) { category in
                            Text(category.localizedTitle).tag(Optional(category))
                        }
                    }
                    Divider()
                    Toggle(tripText("agent.addSecondCity", "Add a second city"), isOn: $addsSecondCity)
                        .frame(minHeight: 44)
                        .disabled(destinations.count < 2 || destination == nil)
                        .accessibilityIdentifier("trip.agent.addSecondCity")
                    if addsSecondCity {
                        Divider()
                        menuRow(tripText("agent.secondCity", "Second city"), selection: $secondDestinationID,
                                identifier: "trip.agent.secondCity") {
                            Text(tripText("agent.chooseCity", "Choose a city")).tag("")
                            ForEach(destinations.filter { $0.id != destinationID }) { city in
                                Text(city.name).tag(city.id)
                            }
                        }
                        Divider()
                        menuRow(tripText("agent.secondLength", "Days in second city"), selection: $secondDayCount,
                                identifier: "trip.agent.secondLength") {
                            ForEach(1...7, id: \.self) { value in Text(value, format: .number).tag(value) }
                        }
                    }
                }
                .pickerStyle(.menu)
                .environment(\.timeZone, calendar.timeZone)
                .environment(\.calendar, calendar)
                .padding(.horizontal, 14)
                .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 18))
                .disabled(generation != nil)

                if typeSize.isAccessibilitySize { draftAction }
            }
            .frame(maxWidth: 580, alignment: .leading)
            .padding(22)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !typeSize.isAccessibilitySize {
                draftAction
                    .frame(maxWidth: 580)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                    .background(CompanionHomeStyle.paper)
            }
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .tint(CompanionHomeStyle.accent)
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
    }

    private var draftAction: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error {
                Text(error)
                    .font(.subheadline)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .accessibilityIdentifier("trip.agent.error")
            }
            Button(action: generate) {
                Group {
                    if generation != nil {
                        HStack(spacing: 8) {
                            ProgressView().tint(CompanionHomeStyle.paper)
                            Text(tripText("agent.drafting", "Drafting your trip…"))
                        }
                    } else {
                        Label(tripText("agent.generate", "Draft my trip"), systemImage: "sparkles")
                    }
                }
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(CompanionHomeStyle.ink)
            .foregroundStyle(CompanionHomeStyle.paper)
            .disabled(destination == nil || (addsSecondCity && secondDestination == nil) || input.tooLong || generation != nil)
            .accessibilityIdentifier("trip.agent.generate")
        }
    }

    private func resetDate() {
        start = scenario.defaultDate(in: calendar)
    }

    private func generate() {
        guard generation == nil, let destination, workspace.scope == TripWorkspace.currentScope,
              !input.tooLong, !addsSecondCity || secondDestination != nil else { return }
        writingIdea = false
        error = nil
        let secondStay = addsSecondCity ? secondDestination.map {
            TripAgentPlanner.Stay(destination: $0, dayCount: secondDayCount)
        } : nil
        let request = TripAgentPlanner.Request(
            destination: destination, scenario: scenario, start: start, dayCount: dayCount, interest: interest,
            coarseOrigin: TripAgentPlanner.coarseOrigin(from: .shared), secondStay: secondStay, idea: idea
        )
        generation = Task {
            defer { generation = nil }
            do {
                let proposal = try await TripAgentPlanner.generate(
                    request, catalog: catalog.allExperiences, preferences: preferences, aiService: aiService,
                    scope: workspace.scope
                )
                guard !Task.isCancelled, workspace.scope == TripWorkspace.currentScope else { return }
                draftName = proposal.plan.title
                draft = proposal
                Haptics.selection()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, workspace.scope == TripWorkspace.currentScope else { return }
                switch error as? TripAgentPlanner.Failure {
                case .noExperiences(let city):
                    self.error = String(
                        format: tripText("agent.noExperiences", "No matching catalog experiences in %@. Try another city or trip style."),
                        city
                    )
                case .noAvailableTimes:
                    self.error = tripText("agent.noTimes", "No catalog experiences fit this time window. Try a different date or trip style.")
                case .timeZoneUnavailable:
                    self.error = tripText("agent.noTimeZone", "Couldn’t find the local time zone. Try again online or choose another city.")
                case nil:
                    self.error = tripText("agent.failed", "Couldn’t prepare the draft. Try again.")
                }
            }
        }
    }

    private func save(_ proposal: TripProposal) {
        guard !didSave, workspace.scope == TripWorkspace.currentScope else { return }
        do {
            let saved = try workspace.applyTrip(proposal)
            didSave = true
            onSaved(saved)
            Haptics.notify(.success)
            dismiss()
        } catch {
            self.error = tripText("error.retry", "Open the latest plan and try again.")
        }
    }
}
