import SwiftUI

@MainActor struct TravelResearchCard: View {
    let reference: TravelResearchReference
    @State private var selected: TravelResearchReference?
    private let service = TravelResearchService.shared
    var body: some View {
        Group {
            if let task = service.visibleTask(reference) {
                Button { selected = reference } label: {
                    VStack(alignment: .leading, spacing: 10) {
                        TravelResearchSummary(task: task)
                        HStack(spacing: 5) {
                            Text(travelText("travel.open", "打开并修改"))
                            Image(systemName: "chevron.forward").font(.caption.bold())
                                .accessibilityHidden(true)
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(CompanionHomeStyle.accent)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier("travel.card.\(reference.taskID)")
            } else if reference.scopeRef == service.currentScope.reference {
                if service.workspace == nil {
                    Text(travelText("travel.restoring", "正在恢复研究。暂不可用时可稍后重试。"))
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(travelText("travel.retryRestore", "重新读取已保存研究")) { Task { await service.refreshIdentity() } }.frame(minHeight: 44)
                } else { Text(travelText("travel.deleted", "这份研究已删除。")) .font(.footnote).foregroundStyle(.secondary) }
            } else {
                Text(travelText("travel.scopeUnavailable", "登录此研究所属账号后可查看资料。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .sheet(item: $selected) { ref in TravelResearchDetail(reference: ref, service: service) }
    }
}
extension TravelResearchReference: Identifiable { var id: UUID { taskID } }
func travelText(_ key: String, _ fallback: String) -> String { NSLocalizedString(key, value: fallback, comment: "Travel research") }

struct TravelResearchSummary: View {
    let task: TravelResearchTask

    private var status: String {
        switch task.state {
        case "completed": travelText("travel.ready", "查看资料与行程草稿")
        case "running": travelText("travel.running", "正在读取资料与整理草稿")
        default: travelText("travel.paused", "研究已暂停 · 已保存的内容仍可查看")
        }
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(task.draft?.plan.title ?? travelText("travel.research", "旅行研究"))
                    .font(.headline)
                Text(status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
            if task.state == "running" {
                ProgressView().controlSize(.small).accessibilityHidden(true)
            } else {
                Image(systemName: task.state == "completed" ? "map" : "pause.circle")
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

func travelTimeLabel(_ time: TravelJSON) -> String {
    travelTimeLabel(TravelStopTime(
        kind: time["kind"].string, instant: time["instant"].string, timezone: time["timezone"].string,
        startLocal: time["startLocal"].string, endLocal: time["endLocal"].string
    ))
}

func travelTimeLabel(_ time: TravelStopTime) -> String {
    let unknown = travelText("travel.timeUnknown", "时间待定")
    guard let zone = time.timezone, let timeZone = TimeZone(identifier: zone) else { return unknown }
    if time.kind == "window", let start = time.startLocal, !start.isEmpty, let end = time.endLocal, !end.isEmpty {
        return start + " – " + end + " · " + zone
    }
    guard time.kind == "fixed", let raw = time.instant, let instant = TravelIdentity.instant(raw) else {
        return unknown
    }
    var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
    style.timeZone = timeZone
    return instant.formatted(style) + " · " + zone
}

func travelStatusLabel(_ value: String) -> String {
    let labels = ["ok": "已读取", "empty": "未找到结果", "complete": "读取完整", "partial": "部分可用", "metadata_only": "仅有元信息", "unknown": "尚未核实", "blocked": "读取受限", "unavailable": "暂不可用", "supported": "有来源依据", "imported": "原文提及，尚未核实", "disputed": "来源有冲突", "uncertain": "结果待核对", "executing": "正在执行", "pending": "等待处理", "failed": "未完成", "succeeded": "已完成", "cancelled": "已取消", "verified": "已读回核验", "mismatch": "内容不一致", "system_reported_saved": "系统报告已保存", "read": "已读取"]
    guard let fallback = labels[value] else { return travelText("travel.status.unknown", "尚未核实") }
    return travelText("travel.status." + value, fallback)
}

func travelFieldLabel(_ raw: String) -> String {
    let field = raw.lowercased()
    for (needle, key, fallback) in [("hour", "hours", "营业时间"), ("address", "address", "地址"), ("booking", "booking", "预约"), ("price", "price", "价格"), ("accessibility", "accessibility", "无障碍设施"), ("route", "route", "交通"), ("safety", "safety", "安全信息"), ("date", "dates", "日期"), ("identity", "identity", "地点信息")] where field.contains(needle) {
        return travelText("travel.field." + key, fallback)
    }
    return travelText("travel.field.note", "资料说明")
}
