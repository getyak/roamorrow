import Foundation

enum AgentExperienceContext {
    /// US-003: Render the `<experience_context>` XML block for a scoped
    /// Experience. Includes identity + metadata only; coordinates are
    /// deliberately omitted so they never leak into the prompt.
    ///
    /// The block leads with a plain-language line naming the place so the model
    /// treats "现在人多吗 / this place / here / 这家" as referring to it, then
    /// lists the identifying fields. Beyond the bare id/title we surface the
    /// display name, local script, neighborhood/address, the one-liner, and the
    /// hard signals (rating, price, hours) when present — everything the agent
    /// needs to actually answer about *this* restaurant instead of guessing.
    static func renderExperienceContext(_ exp: Experience) -> String {
        let category = exp.category.rawValue
        let confidence = exp.confidence.level
        let score = exp.soloScoreDisplay
        let bestTimes = summarizeBestTimes(exp.bestTimes)

        // Optional identifying lines — only emitted when the field carries
        // real content so an OSM-only place doesn't get a wall of "nil". None
        // of these may contain coordinates (guarded by test).
        var lines: [String] = [
            "  id: \(exp.id)",
            "  name: \(exp.shortName)",
            "  title: \(exp.title)",
        ]
        if let local = exp.location.placeNameLocal,
           !local.isEmpty, local != exp.shortName {
            lines.append("  nameLocal: \(local)")
        }
        let oneLiner = exp.oneLiner.trimmingCharacters(in: .whitespacesAndNewlines)
        if !oneLiner.isEmpty {
            lines.append("  oneLiner: \(oneLiner)")
        }
        lines.append("  category: \(category)")
        if let address = exp.location.addressHint,
           !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("  address: \(address)")
        }
        lines.append("  cityCode: \(exp.location.cityCode)")
        if let rating = exp.location.rating {
            lines.append("  rating: \(String(format: "%.1f", rating))/10")
        }
        if let price = exp.location.priceLevel {
            lines.append("  priceLevel: \(String(format: "%.0f", price))/4")
        }
        if let hours = exp.location.openingHours,
           !hours.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("  openingHours: \(hours)")
        }
        lines.append("  bestTimes: \(bestTimes)")
        lines.append("  confidence.level: \(confidence)")
        lines.append("  soloScore.overall: \(score)")

        return """


        <experience_context>
        \(lines.joined(separator: "\n"))
        </experience_context>
        """
    }

    /// Compact human-readable summary of `bestTimes` windows for the prompt.
    /// Example: "07-10, 17-21" or "none" when empty.
    static func summarizeBestTimes(_ windows: [TimeWindow]) -> String {
        guard !windows.isEmpty else { return "none" }
        return windows.map { w in
            String(format: "%02d-%02d", w.startHour, w.endHour)
        }.joined(separator: ", ")
    }
}
