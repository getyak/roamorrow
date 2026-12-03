import SwiftUI
import UIKit

struct CompanionNearbyLocationRequestCard: View {
    let request: CompanionNearbySearch.Request
    let enabled: Bool
    let onLocate: () -> Void
    let onManual: () -> Void
    let onArea: (String) -> Void
    let onCancel: () -> Void

    @State private var area = ""
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(companionText("companion.nearby.requestTitle", "附近查询"), systemImage: "location")
                .font(.subheadline.weight(.semibold)).foregroundStyle(CompanionHomeStyle.accent)
            Text(request.notice ?? status)
                .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
            if request.state.isPending {
                if request.state == .manual || request.state == .denied {
                    TextField(companionText("companion.nearby.manualPlaceholder", "地标、站名或地址"), text: $area)
                        .textFieldStyle(.roundedBorder).submitLabel(.search).onSubmit(submitArea)
                        .accessibilityIdentifier("companion.nearby.request.area")
                    action(companionText("companion.nearby.manualSearch", "在这里查询"),
                           id: "searchArea", run: submitArea)
                        .disabled(area.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if request.state == .denied {
                        action(companionText("companion.location.settings", "打开定位设置"), id: "settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                    action(companionText("companion.nearby.cancelSearch", "取消查询"), id: "cancel", run: onCancel)
                } else {
                    action(companionText("companion.nearby.provideLocation", "提供当前位置"), id: "current", run: onLocate)
                    action(companionText("companion.nearby.enterArea", "手动输入地点"), id: "manual", run: onManual)
                    action(companionText("companion.nearby.withholdLocation", "暂不提供"), id: "withhold", run: onManual)
                }
            }
        }
        .disabled(!enabled)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(CompanionHomeStyle.line).allowsHitTesting(false))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.nearby.request")
    }

    private var status: String {
        switch request.state {
        case .consent:
            let purpose = companionText("companion.nearby.requestPurpose",
                "提供位置后，我会用它查找附近地点并核对步行时间。Roamorrow 保持前台时，同一会话内的附近查询最多可复用这项授权 %lld 分钟。")
            return String.localizedStringWithFormat(purpose, CompanionNearbySearch.locationGrantMinutes)
        case .manual:
            return companionText("companion.nearby.requestManual", "输入一个地点，我会以那里为中心查询。")
        case .denied:
            return companionText("companion.nearby.requestDenied", "定位权限未开启。可以输入一个地点继续查询。")
        case .needsFix:
            return companionText("companion.nearby.requestNoFix", "还没有收到可用的当前位置。可以重新定位或输入一个地点。")
        case .needsAccuracy:
            return companionText("companion.nearby.requestAccuracy", "当前位置太模糊，无法核实步行时间。可以重新定位或输入具体地标。")
        case .cancelled:
            return companionText("companion.nearby.requestCancelled", "查询已取消。")
        case .completed:
            return ""
        }
    }

    private func submitArea() {
        let name = area.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, !name.isEmpty else { return }
        onArea(name)
    }

    private func action(_ label: String, id: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Text(label).font(.subheadline.weight(.semibold)).frame(minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("companion.nearby.request.\(id)")
    }
}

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
