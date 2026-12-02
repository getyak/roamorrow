import SwiftUI
import UIKit

struct CompanionNearbyRouteCard: View {
    let card: CompanionNearbyCardState
    let canChoose: Bool
    let canOpenMap: Bool
    let onChoose: (String) -> Void
    let onMap: (String) -> Void

    @Environment(\.openURL) private var openURL
    @State private var showsAlternatives = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(companionText("companion.routeCard.title", "附近与路线"), systemImage: "map")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(CompanionHomeStyle.accent)
            if let selection = card.selection {
                Text(selection.name)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("companion.routeCard.selected")
            }
            if let route = card.route {
                routeSummary(route)
            } else {
                status
            }
            if let selection = card.selection, canOpenMap {
                Button { onMap(selection.id) } label: {
                    Label(companionText("companion.routeCard.map", "在地图上看"), systemImage: "location")
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("companion.routeCard.map")
            }
            if card.candidates.count > 1 {
                alternatives
            }
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(CompanionHomeStyle.line).allowsHitTesting(false))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.routeCard.\(card.id)")
    }

    private func routeSummary(_ route: CompanionNearbyCardState.Route) -> some View {
        let mode = route.mode == "drive" ? companionText("companion.routeCard.driving", "驾车") : companionText("companion.routeCard.walking", "步行")
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = [.hour, .minute]
        let duration = formatter.string(from: max(60, Double((route.seconds + 30) / 60) * 60)) ?? ""
        let distance = Measurement(value: Double(route.meters), unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided))
        let source = route.approximate
            ? companionText("companion.routeCard.approximate", "Apple 地图估算 · 大致起点")
            : companionText("companion.routeCard.estimate", "Apple 地图估算")
        return VStack(alignment: .leading, spacing: 4) {
            Text(String(format: companionText("companion.routeCard.metrics", "%@约 %@ · %@"), mode, duration, distance))
                .font(.title3.weight(.semibold))
                .accessibilityIdentifier("companion.routeCard.metrics")
            Text(source).font(.caption).foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if card.phase.isWorking { ProgressView().controlSize(.small).accessibilityHidden(true) }
                Text(statusText).font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .accessibilityIdentifier("companion.routeCard.status")
            }
            if card.phase == .needsPermission || card.phase == .needsAccuracy {
                Button(companionText("companion.location.settings", "打开定位设置")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }.frame(minHeight: 44)
            }
            if !card.phase.isWorking, let selection = card.selection {
                Button(card.phase == .routeUnavailable
                    ? companionText("companion.routeCard.retry", "重算路线")
                    : companionText("companion.location.retry", "重新定位")) { onChoose(selection.id) }
                    .frame(minHeight: 44).disabled(!canChoose)
                    .accessibilityIdentifier("companion.routeCard.retry")
            }
        }
    }

    private var alternatives: some View {
        DisclosureGroup(isExpanded: $showsAlternatives) {
            ForEach(card.candidates.filter { $0.id != card.selectedPlaceID }) { candidate in
                Button { onChoose(candidate.id) } label: {
                    HStack {
                        Text(candidate.name).frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.turn.down.right").accessibilityHidden(true)
                    }.font(.subheadline).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!canChoose)
                .accessibilityIdentifier("companion.routeCard.choose.\(candidate.id)")
            }
        } label: {
            Text(String(format: companionText("companion.routeCard.alternatives", "其他候选（%d）"), card.candidates.count - 1))
                .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
        }
        .accessibilityIdentifier("companion.routeCard.alternatives")
    }

    private var statusText: String {
        switch card.phase {
        case .locating: return companionText("companion.location.progress", "正在获取当前位置…")
        case .searching: return companionText("companion.progress.search", "正在查找地点…")
        case .routing: return companionText("companion.location.planningRoute", "正在规划路线…")
        case .ready, .routeUnavailable: return companionText("companion.routeCard.unavailable", "路线暂时算不出来。")
        case .needsLocation: return companionText("companion.routeCard.location", "暂时读不到当前位置。")
        case .needsPermission: return companionText("companion.routeCard.permission", "请允许 Roamorrow 在使用期间访问位置。")
        case .needsAccuracy: return companionText("companion.routeCard.accuracy", "路线需要更准确的起点。")
        }
    }
}
