import SwiftUI

extension FootprintActivity {
    var atlasColor: Color {
        switch self {
        case .running: Color(red: 0.81, green: 0.31, blue: 0.1)
        case .cycling: Color(red: 0.01, green: 0.44, blue: 0.5)
        case .transit, .flight, .boat: Color(red: 0.15, green: 0.34, blue: 0.64)
        case .hiking, .park: Color(red: 0.28, green: 0.43, blue: 0.14)
        case .movement: Color(red: 0.26, green: 0.31, blue: 0.35)
        default: FootprintPaperMap.ink
        }
    }
}

extension FootprintDayStory.Moment {
    private func t(_ key: String) -> String { FootprintText.text("story." + key) }
    private var icon: FootprintStopIcon? { visit?.stopIcon ?? visit?.suggestedStopIcon }

    var symbol: String {
        switch kind {
        case .gap: return "ellipsis"
        case .travel(let activity): return activity.symbol
        case .nearby: return "circle.dotted"
        case .sample: return "smallcircle.filled.circle"
        case .visit:
            if visit?.nightStay != nil { return "moon.fill" }
            switch icon {
            case .home: return "house.fill"
            case .work: return "briefcase.fill"
            case .lodging: return "bed.double.fill"
            case .coffee: return "cup.and.saucer.fill"
            case .food: return "fork.knife"
            case .bakery: return "birthday.cake.fill"
            case .bar: return "wineglass.fill"
            case .outdoors: return "tree.fill"
            case .landmark: return "building.columns.fill"
            case .shopping: return "bag.fill"
            case .transit: return "tram.fill"
            default: return uncertain ? "clock" : "mappin"
            }
        }
    }

    var title: String {
        switch kind {
        case .gap: return t("gap")
        case .nearby: return t("nearby")
        case .sample: return t("sample")
        case .visit:
            if let label = visit?.label, !label.isEmpty { return label }
            if visit?.nightStay != nil { return t("night") }
            if let icon, icon != .pin {
                return visit?.stopIcon != nil ? icon.title : String(format: t("likely"), icon.title)
            }
            return uncertain ? t("visitEstimate") : FootprintActivity.stop.title
        case .travel(let activity):
            if corrected || activity == .movement { return activity.title }
            return String(format: t("likely"), activity.title)
        }
    }

    var subtitle: String { subtitle(includingFixes: true) }

    private func fixCount(_ count: Int) -> String {
        count == 1 ? t("oneFix") : String.localizedStringWithFormat(t("fixes"), count)
    }

    func subtitle(includingFixes: Bool) -> String {
        let duration = end.map { max(0, Int($0.timeIntervalSince(start) / 60)) } ?? 0
        let minutes = duration > 0 ? String.localizedStringWithFormat(t("minutes"), duration) : t("short")
        let length = distance < 1_000 ? String.localizedStringWithFormat(t("meters"), Int(distance.rounded()))
            : String.localizedStringWithFormat(t("km"), distance / 1_000)
        switch kind {
        case .gap: return minutes + " · " + String(format: t("apart"), length)
        case .travel: return minutes + " · " + length
        case .nearby: return fixCount(count)
        case .sample: return t("unknown")
        case .visit:
            var parts: [String] = []
            if let night = visit?.nightStay {
                if night == .lodging { parts.append(t("nightLodging")) }
                else if visit?.label != nil { parts.append(t("night")) }
            }
            if uncertain { parts.append(t("conflict")) }
            if end == nil { parts.append(t("open")) }
            else if !uncertain {
                let compact = !includingFixes && duration > 0
                parts.append(compact ? minutes.replacingOccurrences(of: " ", with: "\u{00a0}") : minutes)
            }
            if includingFixes && count > 1 { parts.append(fixCount(count - 1)) }
            return parts.joined(separator: " · ")
        }
    }

    var evidence: String {
        switch kind {
        case .gap: return t("gapNote")
        case .travel:
            if corrected { return t("edited") }
            return String.localizedStringWithFormat(t(observed ? "live" : "inferred"), count)
        case .sample, .nearby: return t("nearbyNote")
        case .visit:
            var lines = [uncertain ? t("conflictNote") : t("visitNote")]
            if visit?.nightStay != nil { lines.append(t("nightEvidence")) }
            if let accuracy = visit?.accuracy, (0...10_000).contains(accuracy) {
                lines.append(String.localizedStringWithFormat(t("accuracy"), Int(accuracy.rounded())))
            }
            return lines.joined(separator: " ")
        }
    }

    var tint: Color {
        if case .travel(let activity) = kind { return activity.atlasColor }
        if kind == .gap { return Color(red: 0.46, green: 0.39, blue: 0.32) }
        return Color(red: 0.14, green: 0.39, blue: 0.34)
    }
}

struct DayStoryTimeline: View {
    let story: FootprintDayStory
    @State private var limit = 6
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(FootprintText.text("story.heading")).font(.headline).padding(.bottom, 8)
            ForEach(story.moments.prefix(limit)) { item in
                DisclosureGroup {
                    Text(item.evidence)
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 10)
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: item.symbol).font(.subheadline.weight(.medium))
                            .foregroundStyle(.white).frame(width: 32, height: 32)
                            .background(item.tint, in: Circle())
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            if typeSize.isAccessibilitySize { time(item) }
                            Text(item.title).font(.body.weight(.medium)).foregroundStyle(.primary)
                            Text(item.subtitle).font(.footnote).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        if !typeSize.isAccessibilitySize { time(item) }
                    }
                    .padding(.vertical, 10)
                    .accessibilityElement(children: .combine)
                }
                if item.id != story.moments.prefix(limit).last?.id { Divider().padding(.leading, 42) }
            }
            if limit < story.moments.count {
                Button(FootprintText.text("story.more")) { limit += 12 }
                    .frame(minHeight: 44).font(.subheadline.weight(.medium))
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 20))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("footprints.story")
    }

    private func time(_ item: FootprintDayStory.Moment) -> some View {
        Text(item.start, style: .time).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            .fixedSize()
    }
}
