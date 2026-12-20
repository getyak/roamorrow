import MapKit
import SwiftUI
import UIKit

/// Reply-surface text follows the language of the traveler's message, not the
/// interface language, so a Chinese question gets a Chinese card.
@MainActor
private func replyText(_ key: String, _ fallback: String) -> String {
    LanguageService.shared.replyText(key, fallback)
}

struct CompanionNearbyLocationRequestCard: View {
    let request: CompanionNearbySearch.Request
    let preview: CompanionNearbySearch.LocationPreview?
    let publicArea: CompanionHomeSearchArea?
    let enabled: Bool
    let onLocate: () -> Void
    let onManual: () -> Void
    let onArea: (String) -> Void
    let onCancel: () -> Void
    var isExternalAgent = false
    var hasAccess = false

    private var offersPersistentAccess: Bool { request.state == .consent && !isExternalAgent && !hasAccess }

    @State private var area = ""
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if request.state != .cancelled, preview != nil || publicArea?.isValid == true {
                CompanionRequestedLocationMap(preview: preview, publicArea: publicArea)
            }
            VStack(alignment: .leading, spacing: 9) {
                Label(title, systemImage: preview == nil ? "location" : "location.fill")
                    .font(.headline).foregroundStyle(CompanionHomeStyle.ink)
                Text(request.state == .consent && !isExternalAgent ? status : (request.notice ?? status))
                    .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                if request.state.isPending && !showsSharedPosition { actions }
            }
            .padding(14)
        }
        .disabled(!enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CompanionHomeStyle.incoming)
        .clipShape(.rect(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(CompanionHomeStyle.line).allowsHitTesting(false))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.nearby.request")
    }

    private var title: String {
        if let preview {
            return preview.isApproximate
                ? replyText("companion.nearby.positionApproximate", "已提供大致位置")
                : replyText("companion.nearby.positionCurrent", "本次提供的位置")
        }
        return request.state == .cancelled
            ? replyText("companion.nearby.requestTitle", "附近查询")
            : replyText("companion.nearby.requestLocationTitle", "请求当前位置")
    }

    @ViewBuilder private var actions: some View {
        if request.state == .manual || request.state == .denied {
            TextField(replyText("companion.nearby.manualPlaceholder", "地标、站名或地址"), text: $area)
                .textFieldStyle(.roundedBorder).submitLabel(.search).onSubmit(submitArea)
                .accessibilityIdentifier("companion.nearby.request.area")
            action(replyText("companion.nearby.manualSearch", "在这里查询"), id: "searchArea", run: submitArea)
                .buttonStyle(.borderedProminent)
                .disabled(area.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if request.state == .denied {
                action(replyText("companion.location.settings", "打开定位设置"), id: "settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }.buttonStyle(.borderless)
                action(replyText("companion.location.retry", "重新定位"), id: "current", run: onLocate)
                    .buttonStyle(.bordered)
            }
            action(replyText("companion.nearby.cancelSearch", "取消查询"), id: "cancel", run: onCancel)
                .buttonStyle(.borderless)
        } else {
            let label = offersPersistentAccess
                ? replyText("companion.nearby.allowLocation", "允许旅伴使用位置")
                : replyText("companion.nearby.provideLocation", "提供当前位置")
            action(label, id: "current", run: onLocate)
                .buttonStyle(.borderedProminent)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { alternatives }
                VStack(alignment: .leading, spacing: 0) { alternatives }
            }
        }
    }

    @ViewBuilder private var alternatives: some View {
        action(replyText("companion.nearby.enterArea", "手动输入地点"), id: "manual", run: onManual)
            .buttonStyle(.borderless)
        action(replyText("companion.nearby.withholdLocation", "暂不提供"), id: "withhold", run: onCancel)
            .buttonStyle(.borderless)
    }

    private var showsSharedPosition: Bool {
        preview != nil && (request.state == .consent || request.state == .completed)
    }

    private var status: String {
        if showsSharedPosition {
            return replyText("companion.nearby.positionUsed", "已提供位置用于这次查询。")
        }
        switch request.state {
        case .consent:
            if hasAccess { return replyText("companion.nearby.chooseOrigin", "这次从哪里开始查询？") }
            if isExternalAgent { return replyText("companion.nearby.provideLocation", "提供当前位置") }
            return replyText("companion.nearby.requestPurpose",
                "旅伴在前台使用定位。查询当前位置时，系统地图会解析地名和街道，发给当前服务器和模型，回答会保留在聊天记录中。查附近和路线时，地图服务和服务器会收到查询位置。可随时在「设置 → 数据与隐私」关闭。")
        case .manual:
            return replyText("companion.nearby.requestManual", "输入一个地点，我会以那里为中心查询。")
        case .denied:
            return replyText("companion.nearby.requestDenied", "定位权限未开启。可以输入一个地点继续查询。")
        case .needsFix:
            return replyText("companion.nearby.requestNoFix", "还没有收到可用的当前位置。可以重新定位或输入一个地点。")
        case .needsAccuracy:
            return replyText("companion.nearby.requestAccuracy", "当前位置太模糊，无法核实步行时间。可以重新定位或输入具体地标。")
        case .cancelled:
            return replyText("companion.nearby.requestCancelled", "查询已取消。")
        case .completed:
            return replyText("companion.nearby.positionUsed", "已提供位置用于这次查询。")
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
        .accessibilityIdentifier("companion.nearby.request.\(id)")
    }
}

/// Show only the selected public city while the request is unanswered.
/// An approved fix is supplied by the running turn and never reloaded from chat history.
@MainActor
struct CompanionRequestedLocationMap: View {
    let preview: CompanionNearbySearch.LocationPreview?
    let publicArea: CompanionHomeSearchArea?
    @State private var coordinateSpace = MapKitCoordinateSpace.shared

    var body: some View {
        let center = preview.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            ?? publicArea.flatMap { $0.isValid ? CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) : nil }
        let span: Double = preview.map { $0.isApproximate ? 4_000 : 750 } ?? 8_000
        return ZStack(alignment: .topLeading) {
            if let center, let display = coordinateSpace.renderProjection().coordinate(for: center) {
                Map(initialPosition: .region(.init(center: display, latitudinalMeters: span, longitudinalMeters: span)),
                    interactionModes: []) {
                    if preview != nil {
                        Marker(replyText("companion.nearby.positionCurrent", "本次提供的位置"), coordinate: display)
                            .tint(CompanionHomeStyle.accent)
                    }
                }
                .id(preview?.turnID.uuidString ?? publicArea?.cityCode ?? "map-preview")
            } else if let preview {
                // Keep the actual fix usable if MapKit cannot verify its render datum.
                Text(verbatim: String(format: "%.5f, %.5f", locale: Locale(identifier: "en_US_POSIX"),
                                      preview.latitude, preview.longitude))
                    .font(.callout.monospacedDigit())
                    .privacySensitive()
            } else {
                CompanionHomeStyle.outgoing
                    .overlay {
                        Image(systemName: "map")
                            .font(.system(size: 34, weight: .light))
                            .foregroundStyle(CompanionHomeStyle.accent)
                    }
            }
            if preview == nil {
                Text(replyText("companion.nearby.publicMapPreview", "公开地图预览"))
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(CompanionHomeStyle.paper, in: Capsule())
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .padding(10)
            }
        }
        .frame(height: 132)
        .task(id: preview) {
            guard let preview else { return }
            let point = CLLocationCoordinate2D(latitude: preview.latitude, longitude: preview.longitude)
            try? await coordinateSpace.prepare(near: point, for: .rendering)
        }
        .accessibilityHidden(true)
    }
}

struct CompanionNearbyRouteCard: View {
    let card: CompanionNearbyCardState
    let canChoose: Bool
    let canOpenMap: Bool
    let onChoose: (String) -> Void
    let onMap: (String) -> Void
    var locationAccess: CompanionLocationAccess?
    @State private var pendingChoice: String?

    private func choose(_ id: String) {
        if locationAccess?.isEnabled == false { pendingChoice = id }
        else { onChoose(id) }
    }

    @Environment(\.openURL) private var openURL
    @State private var showsAlternatives = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(replyText("companion.routeCard.title", "附近与路线"), systemImage: "map")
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
                    Label(replyText("companion.routeCard.map", "在地图上看"), systemImage: "location")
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
        .alert(replyText("companion.nearby.allowLocation", "允许旅伴使用位置"),
               isPresented: Binding(get: { pendingChoice != nil }, set: { if !$0 { pendingChoice = nil } }),
               presenting: pendingChoice) { id in
            Button(replyText("companion.nearby.allowLocation", "允许旅伴使用位置")) {
                guard canChoose, let locationAccess else { return }
                locationAccess.setEnabled(true)
                onChoose(id)
            }
            Button(replyText("companion.nearby.withholdLocation", "暂不提供"), role: .cancel) {}
        } message: { _ in
            Text(replyText("companion.nearby.requestPurpose", "旅伴在前台使用定位。查询当前位置时，系统地图会解析地名和街道，发给当前服务器和模型，回答会保留在聊天记录中。查附近和路线时，地图服务和服务器会收到查询位置。可随时在「设置 → 数据与隐私」关闭。"))
        }
    }

    private func routeSummary(_ route: CompanionNearbyCardState.Route) -> some View {
        let mode = route.mode == "drive" ? replyText("companion.routeCard.driving", "驾车") : replyText("companion.routeCard.walking", "步行")
        let locale = LanguageService.shared.replyLocale
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = [.hour, .minute]
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        formatter.calendar = calendar
        let duration = formatter.string(from: max(60, Double((route.seconds + 30) / 60) * 60)) ?? ""
        let distance = Measurement(value: Double(route.meters), unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided).locale(locale))
        let source = route.approximate
            ? replyText("companion.routeCard.approximate", "Apple 地图估算 · 大致起点")
            : replyText("companion.routeCard.estimate", "Apple 地图估算")
        return VStack(alignment: .leading, spacing: 4) {
            Text(String(format: replyText("companion.routeCard.metrics", "%@约 %@ · %@"), mode, duration, distance))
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
                Button(replyText("companion.location.settings", "打开定位设置")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }.frame(minHeight: 44)
            }
            if !card.phase.isWorking, let selection = card.selection {
                Button(card.phase == .routeUnavailable
                    ? replyText("companion.routeCard.retry", "重算路线")
                    : replyText("companion.location.retry", "重新定位")) { choose(selection.id) }
                    .frame(minHeight: 44).disabled(!canChoose)
                    .accessibilityIdentifier("companion.routeCard.retry")
            }
        }
    }

    private var alternatives: some View {
        DisclosureGroup(isExpanded: $showsAlternatives) {
            ForEach(card.candidates.filter { $0.id != card.selectedPlaceID }) { candidate in
                Button { choose(candidate.id) } label: {
                    HStack {
                        Text(candidate.name).frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.turn.down.right").accessibilityHidden(true)
                    }.font(.subheadline).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!canChoose)
                .accessibilityIdentifier("companion.routeCard.choose.\(candidate.id)")
            }
        } label: {
            Text(String(format: replyText("companion.routeCard.alternatives", "其他候选（%d）"), card.candidates.count - 1))
                .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
        }
        .accessibilityIdentifier("companion.routeCard.alternatives")
    }

    private var statusText: String {
        switch card.phase {
        case .locating: return replyText("companion.location.progress", "正在获取当前位置…")
        case .searching: return replyText("companion.progress.search", "正在查找地点…")
        case .routing: return replyText("companion.location.planningRoute", "正在规划路线…")
        case .ready, .routeUnavailable: return replyText("companion.routeCard.unavailable", "路线暂时算不出来。")
        case .needsLocation: return replyText("companion.routeCard.location", "暂时读不到当前位置。")
        case .needsPermission: return replyText("companion.routeCard.permission", "请允许 Roamorrow 在使用期间访问位置。")
        case .needsAccuracy: return replyText("companion.routeCard.accuracy", "路线需要更准确的起点。")
        }
    }
}
