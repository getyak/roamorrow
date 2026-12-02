import Foundation

struct TripImportSource: Sendable {
    let id: String
    let name: String
    let text: String
}

struct ImportedTrip: Codable, Equatable, Identifiable, Sendable {
    struct Event: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let date: String?
        let time: String?
        let endTime: String?
        let allDay: Bool
        let title: String
        let location: String?
        let timezone: String?
        let sourceName: String
        let excerpt: String
        var sourceDetailsNeedReview: Bool? = nil

        func sameSourceEvent(as other: Self) -> Bool {
            date == other.date && time == other.time && endTime == other.endTime && allDay == other.allDay
                && title == other.title && location == other.location && timezone == other.timezone
                && sourceName == other.sourceName && excerpt == other.excerpt
        }
    }

    struct Day: Identifiable {
        let date: String?
        let events: [Event]
        var id: String { date ?? "undated" }

        var reviewIDs: Set<UUID> {
            guard date != nil else { return [] }
            var ids: Set<UUID> = []
            for (index, left) in events.enumerated() {
                guard let start = left.time else { continue }
                for right in events.dropFirst(index + 1) {
                    guard let otherStart = right.time, left.timezone == right.timezone else { continue }
                    let sameActivity = left.title.compare(right.title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                        && left.location == right.location
                    if sameActivity && start == otherStart && left.endTime == right.endTime { continue }
                    let overlap = left.timezone != nil && (left.endTime.map { $0 > otherStart } ?? false)
                        && (right.endTime.map { $0 > start } ?? false)
                    if (sameActivity && left.sourceName != right.sourceName && (start != otherStart || (left.endTime != nil && right.endTime != nil && left.endTime != right.endTime))) || overlap {
                        ids.insert(left.id)
                        ids.insert(right.id)
                    }
                }
            }
            return ids
        }
    }

    let id: UUID
    let title: String
    private(set) var events: [Event]
    var skippedRows: Int
    var unreadFiles: [String] = []
    var partialFiles: [String] = []
    var version = 1

    var days: [Day] {
        Dictionary(grouping: events, by: \.date).map { date, entries in
            .init(date: date, events: entries.enumerated().sorted { left, right in
                func order(_ event: Event) -> String { event.allDay ? "" : event.time ?? "~" }
                let a = order(left.element), b = order(right.element)
                return a == b ? left.offset < right.offset : a < b
            }.map(\.element))
        }.sorted { ($0.date ?? "~") < ($1.date ?? "~") }
    }

    func adding(_ other: Self) -> Self {
        var merged = self
        for event in other.events where !merged.events.contains(where: { $0.sameSourceEvent(as: event) }) {
            merged.events.append(event)
        }
        merged.skippedRows += other.skippedRows
        merged.unreadFiles = Array(Set(unreadFiles + other.unreadFiles)).sorted()
        merged.partialFiles = Array(Set(partialFiles + other.partialFiles)).sorted()
        return merged
    }
}

enum TripImportMarkdown {
    enum Failure: Error { case invalidDocument, noGroundedEvents, noReadableFiles }
    static let marker = "<!-- roamorrow-itinerary:v1 -->"

    static func parse(_ markdown: String, sources: [TripImportSource]) throws -> ImportedTrip {
        guard markdown.utf8.count <= 64_000 else { throw Failure.invalidDocument }
        var lines = markdown.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let first = lines.first, ["```markdown", "```md", "```"].contains(first.lowercased()), lines.last == "```" {
            lines = Array(lines.dropFirst().dropLast())
        }
        guard lines.count >= 3, lines[0].hasPrefix("# "), lines[1] == marker,
              let title = field(lines[0].dropFirst(2), limit: 160) else { throw Failure.invalidDocument }
        let byID = Dictionary(sources.map { ($0.id, ($0.name, normalized($0.text))) }, uniquingKeysWith: { first, _ in first })
        let dates = DateFormatter()
        dates.locale = Locale(identifier: "en_US_POSIX")
        dates.calendar = Calendar(identifier: .gregorian)
        dates.timeZone = .gmt
        dates.dateFormat = "yyyy-MM-dd"
        var hasDate = false
        var date: String?
        var events: [ImportedTrip.Event] = []
        var skipped = 0
        for line in lines.dropFirst(2) {
            if line.hasPrefix("## ") {
                let heading = String(line.dropFirst(3))
                hasDate = heading == "?" || (heading.utf8.count == 10 && dates.date(from: heading).map { dates.string(from: $0) == heading } == true)
                date = hasDate && heading != "?" ? heading : nil
                continue
            }
            guard hasDate, line.hasPrefix("- "), events.count < 200 else { skipped += 1; continue }
            let parts = line.dropFirst(2).split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 6, let label = field(parts[1], limit: 160), label != "?",
                  let location = field(parts[2], limit: 250),
                  parts[3] == "?" || TimeZone(identifier: parts[3]) != nil,
                  let source = byID[parts[4]],
                  let excerpt = field(parts[5], limit: 300), excerpt.count >= 2,
                  source.1.contains(normalized(excerpt)) else { skipped += 1; continue }
            let time = parts[0]
            let range = time.split(separator: "-", omittingEmptySubsequences: false)
            let fixed = (1...2).contains(range.count) && range.allSatisfy(validTime)
            guard time == "?" || time == "all-day" || (fixed && (range.count == 1 || range[0] < range[1])) else {
                skipped += 1
                continue
            }
            let start = fixed ? String(range[0]) : nil
            let end = range.count == 2 ? String(range[1]) : nil
            let place = location == "?" ? nil : location
            let event = ImportedTrip.Event(id: UUID(), date: date, time: start, endTime: end, allDay: time == "all-day",
                                           title: label, location: place,
                                           timezone: parts[3] == "?" ? nil : parts[3], sourceName: source.0, excerpt: excerpt,
                                           sourceDetailsNeedReview: needsFieldReview(date: date, times: [start, end].compactMap { $0 },
                                                                                     place: place, excerpt: excerpt))
            if !events.contains(where: { $0.sameSourceEvent(as: event) }) { events.append(event) }
        }
        guard !events.isEmpty else { throw Failure.noGroundedEvents }
        return ImportedTrip(id: UUID(), title: title, events: events, skippedRows: skipped)
    }

    // An exact quote confirms its provenance. Fields reformatted or inferred by
    // the model remain visible but are labeled for review when the quote cannot confirm them.
    private static func needsFieldReview(date: String?, times: [String], place: String?, excerpt: String) -> Bool {
        let quote = normalized(excerpt).replacingOccurrences(of: "：", with: ":")
        if let date {
            let compact = date.replacingOccurrences(of: "-", with: "")
            let slashes = date.replacingOccurrences(of: "-", with: "/")
            if ![date, compact, slashes].contains(where: { containsValue($0, in: quote) }) { return true }
        }
        for time in times {
            let readable = time.first == "0" ? String(time.dropFirst()) : time
            let compact = "T" + time.replacingOccurrences(of: ":", with: "")
            let basicISOTime = quote.range(of: compact + #"[0-5][0-9](?:Z|(?![0-9]))"#, options: .regularExpression) != nil
            if !basicISOTime && ![time, readable].contains(where: { containsValue($0, in: quote) }) { return true }
        }
        if let place, !quote.localizedCaseInsensitiveContains(normalized(place)) { return true }
        return false
    }

    private static func containsValue(_ value: String, in quote: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: value)
        return quote.range(of: "(?<![0-9])" + escaped + "(?![0-9])", options: .regularExpression) != nil
    }

    private static func field<T: StringProtocol>(_ value: T, limit: Int) -> String? {
        let text = value.trimmingCharacters(in: .whitespaces)
        return !text.isEmpty && text.count <= limit && !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) ? text : nil
    }

    private static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").precomposedStringWithCanonicalMapping
    }

    private static func validTime(_ time: Substring) -> Bool {
        let bytes = Array(time.utf8)
        guard bytes.count == 5, bytes[2] == 58, [bytes[0], bytes[1], bytes[3], bytes[4]].allSatisfy({ (48...57).contains($0) }) else { return false }
        return (bytes[0] - 48) * 10 + bytes[1] - 48 < 24 && (bytes[3] - 48) * 10 + bytes[4] - 48 < 60
    }
}
