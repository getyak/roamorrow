import SwiftUI

extension FootprintTimeFilter {
    var title: String {
        switch self {
        case .all: return FootprintText.text("filterAll")
        case .today: return FootprintText.text("today")
        case .week: return FootprintText.text("filterWeek")
        case .month: return FootprintText.text("filterMonth")
        case .custom(let dates):
            let calendar = Calendar.current
            let includesYear = !calendar.isDate(dates.lowerBound, equalTo: Date(), toGranularity: .year)
                || !calendar.isDate(dates.upperBound, equalTo: Date(), toGranularity: .year)
            let style: Date.FormatStyle = includesYear ? .dateTime.year().month(.abbreviated).day() : .dateTime.month(.abbreviated).day()
            let start = dates.lowerBound.formatted(style)
            return dates.lowerBound == dates.upperBound
                ? start : String.localizedStringWithFormat(FootprintText.text("timeRange"), start, dates.upperBound.formatted(style))
        }
    }
}

extension FootprintHistory {
    func cityName(_ id: String?) -> String? {
        if id == FootprintCity.unassignedID { return FootprintText.text("filterUnassigned") }
        return cities.first { $0.id == id }?.name
    }

    func title(for filter: FootprintFilter) -> String {
        guard let city = cityName(filter.cityID) else { return filter.time.title }
        return filter.time == .all ? city : [city, filter.time.title].joined(separator: " · ")
    }
}

struct FootprintFilterSheet: View {
    let history: FootprintHistory
    let desktop: Bool
    let apply: (FootprintFilter) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var draft: FootprintFilter
    @State private var expandingRange: Bool

    init(history: FootprintHistory, filter: FootprintFilter, desktop: Bool, apply: @escaping (FootprintFilter) -> Void) {
        self.history = history
        self.desktop = desktop
        self.apply = apply
        _draft = State(initialValue: filter)
        if case .custom = filter.time { _expandingRange = State(initialValue: true) }
        else { _expandingRange = State(initialValue: false) }
    }

    private var dates: Binding<ClosedRange<Date>> {
        Binding {
            if case .custom(let days) = draft.time {
                let start = min(max(days.lowerBound, history.domain.lowerBound), history.today)
                return start...min(max(days.upperBound, start), history.today)
            }
            return history.domain
        } set: { draft.time = .custom($0) }
    }

    var body: some View {
        Group {
            if desktop {
                VStack(spacing: 0) {
                    header
                        .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 15)
                    ViewThatFits(in: .vertical) {
                        controls.fixedSize(horizontal: false, vertical: true)
                        ScrollView { controls }
                    }
                    actionBar
                }
                .frame(width: 384)
                .frame(maxHeight: 610)
                .background(CompanionHomeStyle.paper)
            } else {
                ScrollView {
                    VStack(spacing: 22) {
                        header.padding(.horizontal, 20)
                        controls
                    }
                    .padding(.top, 23)
                    .padding(.bottom, 10)
                    .frame(maxWidth: 530)
                    .frame(maxWidth: .infinity)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { actionBar }
                .background(CompanionHomeStyle.paper.ignoresSafeArea())
                .presentationDetents(typeSize.isAccessibilitySize || expandingRange ? [.large] : [.height(425), .large])
                .presentationDragIndicator(.visible)
            }
        }
        .presentationCompactAdaptation(desktop ? .popover : .sheet)
        .foregroundStyle(CompanionHomeStyle.ink)
        .tint(FootprintStyle.accent)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(FootprintText.text("filterTitle"))
                    .font(.system(desktop ? .title2 : .title, design: .serif))
                    .accessibilityAddTraits(.isHeader)
                Text(history.title(for: draft))
                    .font(.footnote)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            Spacer(minLength: 4)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.medium))
                    .frame(width: 44, height: 44)
                    .background(CompanionHomeStyle.incoming, in: Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(FootprintText.text("cancel"))
            .accessibilityIdentifier("footprints.filter.cancel")
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 18) {
            timeSection
            if !history.cities.isEmpty || history.hasUnassigned {
                citySection
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    private var timeSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            heading("filterTime")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: typeSize.isAccessibilitySize ? 2 : 4), spacing: 7) {
                timeChip(.all, id: "all")
                timeChip(.today, id: "today")
                timeChip(.week, id: "week", title: FootprintText.text("filterPreset.week"))
                timeChip(.month, id: "month", title: FootprintText.text("filterPreset.month"))
            }
            Button {
                if expandingRange {
                    expandingRange = false
                } else {
                    prepareCustomDates()
                    expandingRange = true
                }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "calendar")
                    let layout = typeSize >= .xxLarge
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                        : AnyLayout(HStackLayout(spacing: 8))
                    layout {
                        Text(FootprintText.text("filterCustom")).fontWeight(.medium)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if case .custom = draft.time, !expandingRange {
                            Text(draft.time.title)
                                .font(.footnote)
                                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    Image(systemName: expandingRange ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 13)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 13))
            .accessibilityIdentifier("footprints.filter.custom")
            .disabled(history.days.isEmpty)

            if expandingRange {
                VStack(spacing: 10) {
                    FootprintRangeSlider(days: dates, domain: history.domain, calendar: history.calendar,
                                         activity: history.matchingDays(FootprintFilter(cityID: draft.cityID)))
                    let layout = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 9))
                        : AnyLayout(HStackLayout(spacing: 10))
                    layout {
                        dateField("filterFrom", id: "startDate", selection: Binding {
                            dates.wrappedValue.lowerBound
                        } set: {
                            let start = min(history.calendar.startOfDay(for: $0), dates.wrappedValue.upperBound)
                            dates.wrappedValue = start...dates.wrappedValue.upperBound
                        },
                        in: history.domain.lowerBound...dates.wrappedValue.upperBound)
                        dateField("filterTo", id: "endDate", selection: Binding {
                            dates.wrappedValue.upperBound
                        } set: {
                            let end = max(history.calendar.startOfDay(for: $0), dates.wrappedValue.lowerBound)
                            dates.wrappedValue = dates.wrappedValue.lowerBound...end
                        },
                        in: dates.wrappedValue.lowerBound...history.today)
                    }
                    .font(.footnote)
                }
                .padding(12)
                .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 15))
            }
        }
    }

    private func prepareCustomDates() {
        if case .custom = draft.time { return }
        let current = draft.time.days(endingOn: history.today, calendar: history.calendar)
        let earliest = max(current?.lowerBound ?? history.domain.lowerBound, history.domain.lowerBound)
        let latest = min(current?.upperBound ?? history.today, history.today)
        draft.time = .custom(min(earliest, latest)...latest)
    }

    private func dateField(_ key: String, id: String, selection: Binding<Date>, in bounds: ClosedRange<Date>) -> some View {
        let title = FootprintText.text(key)
        return VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            DatePicker(title, selection: selection, in: bounds, displayedComponents: .date)
                .datePickerStyle(.compact)
                .labelsHidden()
                .accessibilityLabel(title)
                .accessibilityIdentifier("footprints.filter.\(id)")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var citySection: some View {
        VStack(alignment: .leading, spacing: 9) {
            heading("filterCity")
            VStack(spacing: 0) {
                cityRow(FootprintText.text("filterAllCities"), id: nil)
                ForEach(history.cities) { city in
                    Divider().padding(.horizontal, 14)
                    cityRow(city.name, id: city.id)
                }
                if history.hasUnassigned {
                    Divider().padding(.horizontal, 14)
                    cityRow(FootprintText.text("filterUnassigned"), id: FootprintCity.unassignedID)
                }
            }
            .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 15))
        }
    }

    private var actionBar: some View {
        let days = history.matchingDays(draft)
        let summary = days.isEmpty ? FootprintText.text(history.days.isEmpty ? "filterEmpty" : "filterNoMatches")
            : String.localizedStringWithFormat(FootprintText.text("filterDays"), days.count)
        return VStack(alignment: .leading, spacing: 8) {
            Divider().foregroundStyle(CompanionHomeStyle.line)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    resultLabel(summary)
                    Spacer(minLength: 0)
                    resetButton
                }
                VStack(alignment: .leading, spacing: 6) {
                    resultLabel(summary)
                    resetButton
                }
            }
            Button {
                apply(draft)
                dismiss()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "map")
                    Text(FootprintText.text("filterShowMap"))
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .background(FootprintStyle.accent, in: .rect(cornerRadius: 12))
            .accessibilityIdentifier("footprints.filter.apply")
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .padding(.bottom, 14)
        .background(CompanionHomeStyle.paper)
    }

    private func resultLabel(_ summary: String) -> some View {
        Label(summary, systemImage: "point.topleft.down.to.point.bottomright.curvepath")
            .font(.footnote.weight(.medium))
            .foregroundStyle(CompanionHomeStyle.secondaryInk)
    }

    private var resetButton: some View {
        Button {
            draft = FootprintFilter()
            expandingRange = false
        } label: {
            Text(FootprintText.text("filterReset"))
                .font(.footnote.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(FootprintStyle.accent)
        .disabled(!draft.isActive)
        .opacity(draft.isActive ? 1 : 0.45)
        .accessibilityIdentifier("footprints.filter.reset")
    }

    private func heading(_ key: String) -> some View {
        Text(FootprintText.text(key))
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }

    private func timeChip(_ period: FootprintTimeFilter, id: String, title: String? = nil) -> some View {
        let selected = draft.time == period
        return Button {
            draft.time = period
            expandingRange = false
        } label: {
            Text(title ?? period.title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(selected ? Color(uiColor: .systemBackground) : CompanionHomeStyle.ink)
                .background(selected ? FootprintStyle.accent : CompanionHomeStyle.incoming,
                            in: .rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(period.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("footprints.filter.time.\(id)")
    }

    private func cityRow(_ title: String, id: String?) -> some View {
        let selected = draft.cityID == id
        let count = history.matchingDays(FootprintFilter(time: draft.time, cityID: id)).count
        return Button { draft.cityID = id } label: {
            HStack(spacing: 12) {
                Text(title)
                Spacer()
                if count > 0 {
                    Text(count.formatted())
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(String.localizedStringWithFormat(FootprintText.text("filterDays"), count))
                }
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.body)
                    .foregroundStyle(selected ? FootprintStyle.accent : Color.secondary.opacity(0.45))
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("footprints.filter.city.\(id ?? "all")")
    }
}

private struct FootprintRangeSlider: View {
    @Binding var days: ClosedRange<Date>
    let domain: ClosedRange<Date>
    let calendar: Calendar
    let activity: [FootprintHistory.Day]
    @State private var dragging: Endpoint?
    @Environment(\.layoutDirection) private var layoutDirection

    private enum Endpoint { case start, end }
    private var dayCount: Int { max(0, offset(domain.upperBound)) }
    private let inset: CGFloat = 14

    var body: some View {
        GeometryReader { proxy in
            let span = max(1, proxy.size.width - inset * 2)
            let start = position(days.lowerBound, span: span)
            let end = position(days.upperBound, span: span)
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    drawActivity(in: context, span: span, height: size.height)
                }
                Capsule().fill(.secondary.opacity(0.20))
                    .frame(width: span, height: 3)
                    .offset(x: inset, y: 39)
                Capsule().fill(FootprintStyle.accent)
                    .frame(width: max(2, abs(end - start)), height: 3)
                    .offset(x: min(start, end), y: 39)
                thumb(at: start)
                if end != start { thumb(at: end) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard dayCount > 0 else { return }
                    let coordinate = layoutDirection == .rightToLeft
                        ? span + inset - value.location.x : value.location.x - inset
                    let fraction = min(1, max(0, coordinate / span))
                    let target = Int((fraction * CGFloat(dayCount)).rounded())
                    let from = offset(days.lowerBound)
                    let to = offset(days.upperBound)
                    if dragging == nil {
                        if from == to {
                            if target == from { return }
                            dragging = target < from ? .start : .end
                        } else {
                            dragging = abs(target - from) < abs(target - to) ? .start : .end
                        }
                    }
                    if let dragging { set(dragging, to: target) }
                }
                .onEnded { _ in dragging = nil })
        }
        .frame(height: 59)
        .accessibilityHidden(true)
    }

    private func thumb(at x: CGFloat) -> some View {
        Circle()
            .fill(Color(uiColor: .systemBackground))
            .overlay(Circle().strokeBorder(FootprintStyle.accent, lineWidth: 2))
            .frame(width: 19, height: 19)
            .shadow(color: FootprintStyle.accent.opacity(0.14), radius: 2, y: 1)
            .position(x: x, y: 40)
            .allowsHitTesting(false)
    }

    private func offset(_ day: Date) -> Int {
        calendar.dateComponents([.day], from: domain.lowerBound, to: day).day ?? 0
    }

    private func position(_ date: Date, span: CGFloat) -> CGFloat {
        let fraction = min(1, max(0, CGFloat(offset(date)) / CGFloat(max(dayCount, 1))))
        return inset + span * (layoutDirection == .rightToLeft ? 1 - fraction : fraction)
    }

    private func set(_ endpoint: Endpoint, to offset: Int) {
        guard let date = calendar.date(byAdding: .day, value: offset, to: domain.lowerBound) else { return }
        switch endpoint {
        case .start: days = min(date, days.upperBound)...days.upperBound
        case .end: days = days.lowerBound...max(date, days.lowerBound)
        }
    }

    private func drawActivity(in context: GraphicsContext, span: CGFloat, height: CGFloat) {
        let count = min(51, max(1, dayCount + 1))
        var amounts = Array(repeating: 0, count: count)
        for day in activity {
            let bucket = min(count - 1, max(0, offset(day.date) * count / max(1, dayCount + 1)))
            amounts[bucket] += day.entryCount
        }
        let maximum = max(1, amounts.max() ?? 0)
        let step = span / CGFloat(count)
        for (index, amount) in amounts.enumerated() where amount > 0 {
            let column = layoutDirection == .rightToLeft ? count - 1 - index : index
            let barHeight = 4 + 25 * sqrt(CGFloat(amount) / CGFloat(maximum))
            let x = inset + CGFloat(column) * step + step / 2
            let isSelected = (min(position(days.lowerBound, span: span), position(days.upperBound, span: span)) - step / 2 ...
                              max(position(days.lowerBound, span: span), position(days.upperBound, span: span)) + step / 2).contains(x)
            let width = min(7, step * 0.56)
            let rect = CGRect(x: x - width / 2, y: height - 25 - barHeight, width: width, height: barHeight)
            context.fill(Path(roundedRect: rect, cornerRadius: min(2, width / 2)),
                         with: .color(isSelected ? FootprintStyle.accent.opacity(0.35) : .secondary.opacity(0.20)))
        }
    }
}

struct FootprintHistoryJournal: View {
    let days: [FootprintHistory.Day]
    let scope: String
    let summary: String
    var allowedEntryIDs: ((Date) -> Set<UUID>)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section { FootprintReviewLinks() }
                Section {
                    ForEach(Array(days.reversed())) { day in
                        NavigationLink {
                            FootprintJournalView(date: day.date, fixedDay: true,
                                                 allowedEntryIDs: allowedEntryIDs?(day.date), inHistory: true)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(day.date.formatted(.dateTime.year().month(.abbreviated).day().weekday(.abbreviated)))
                                    .fontWeight(.medium)
                                Text(detail(for: day))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(minHeight: 45)
                        }
                        .accessibilityIdentifier("footprints.history.day")
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(scope)
                        Text(summary).font(.caption).foregroundStyle(.secondary)
                    }.textCase(nil)
                }
            }
            .navigationTitle(FootprintText.text("mapJournal"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FootprintText.text("done")) { dismiss() }
                }
            }
        }
    }

    private func detail(for day: FootprintHistory.Day) -> String {
        let counts = [
            day.stops > 0 ? String.localizedStringWithFormat(FootprintText.text("visitCount"), day.stops) : nil,
            day.photos > 0 ? String.localizedStringWithFormat(FootprintText.text("photoCount"), day.photos) : nil
        ].compactMap { $0 }
        return counts.isEmpty ? FootprintText.text("filterTrackRecorded") : counts.joined(separator: " · ")
    }
}
