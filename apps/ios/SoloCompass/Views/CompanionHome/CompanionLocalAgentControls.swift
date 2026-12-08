#if targetEnvironment(macCatalyst)
import SwiftUI

@MainActor
struct CompanionLocalAgentMenu: View {
    let store: CompanionHomeStore
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let title = companionText("acp.composer.agent", "选择回复助手")
        let selectedName = (store.activeLocalAgent ?? store.selectedLocalAgent)?.name ?? "Roamorrow"
        return Menu {
            option(nil, name: "Roamorrow")
            ForEach(LocalACPAgent.allCases) { agent in
                option(agent, name: agent.name)
            }
            Divider()
            Button(companionText("acp.composer.refresh", "刷新本地助手状态"), systemImage: "arrow.clockwise") {
                Task { await store.refreshLocalAgents() }
            }
            .accessibilityIdentifier("companion.composer.agent.refresh")
        } label: {
            HStack(spacing: 6) {
                Text(selectedName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(CompanionHomeStyle.ink)
            .padding(.horizontal, 10)
            .frame(minHeight: typeSize.isAccessibilitySize ? 44 : 28)
            .background(CompanionHomeStyle.accent.opacity(0.08), in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .help(title)
        .layoutPriority(1)
        .accessibilityLabel(title)
        .accessibilityValue(selectedName)
        .accessibilityIdentifier("companion.composer.agent")
    }

    private func option(_ agent: LocalACPAgent?, name: String) -> some View {
        let unavailable = agent.map { !store.localAgentsAvailable.contains($0) } ?? false
        let selected = store.selectedLocalAgent == agent
        let title = unavailable
            ? String(format: companionText("acp.composer.optionUnavailable", "%@（暂不可用）"), name)
            : name
        return Button {
            store.selectedLocalAgent = agent
            if unavailable { Task { await store.refreshLocalAgents() } }
        } label: {
            if selected { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("companion.composer.agent.\(agent?.rawValue ?? "roamorrow")")
    }
}

@MainActor
struct CompanionLocalAgentActivity: View {
    let store: CompanionHomeStore
    let agent: LocalACPAgent
    let approval: LocalACPChatApproval?
    let isActive: Bool
    let onPreviewChange: () -> Void

    var body: some View {
        let session = store.localACP
        let preview = session.liveText
        let toolName = session.toolName
        return VStack(alignment: .leading, spacing: 8) {
            Text(agent.name)
                .companionMetadata()
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .padding(.leading, 4)
            if !preview.isEmpty {
                CompanionFormattedMessageText(response: preview, isUser: false)
                    .equatable()
                    .font(.body)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(minHeight: 36, alignment: .leading)
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .accessibilityIdentifier("companion.activity.agent.reply")
            }
            if let approval {
                approvalControls(approval)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    if store.workingProgress == .authorizingLocation {
                        Text(companionText("companion.nearby.authorizing", "正在等待定位授权…"))
                    } else if store.workingProgress == .locating {
                        Text(companionText("companion.location.progress", "正在获取当前位置…"))
                    } else if let tool = toolName {
                        Text(tool)
                            .accessibilityIdentifier("companion.activity.agent.tool")
                    } else if preview.isEmpty {
                        Text(companionText("acp.status.responding", "正在回复…"))
                    }
                }
                .font(.caption)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .padding(.leading, 4)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.activity.agent")
        .onChange(of: preview) { _, _ in onPreviewChange() }
    }

    private func approvalControls(_ approval: LocalACPChatApproval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(companionText("acp.permission", "工具请求权限"), systemImage: "hand.raised")
                .font(.caption)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
            Text(approval.title).font(.subheadline.weight(.semibold))
            if let details = approval.details, !details.isEmpty {
                Text(details).font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .textSelection(.enabled)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    approvalActions(approval)
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) {
                    approvalActions(approval)
                }
            }
            .disabled(!isActive)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .foregroundStyle(CompanionHomeStyle.ink)
        .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.activity.agent.approval")
    }

    @ViewBuilder
    private func approvalActions(_ approval: LocalACPChatApproval) -> some View {
        ForEach(approval.choices, id: \.id) { choice in
            Button(choice.name) { decide(choice.id, approvalID: approval.id) }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("companion.activity.agent.approval.choice.\(choice.id)")
        }
        Button(companionText("acp.stop", "停止")) {
            guard isActive, store.localACP.approval?.id == approval.id else { return }
            store.cancel()
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("companion.activity.agent.approval.stop")
    }

    private func decide(_ choice: String, approvalID: UUID) {
        guard isActive, store.localACP.approval?.id == approvalID else { return }
        store.decideLocalACP(choice)
    }
}
@MainActor
struct CompanionLocalRouteCard: View {
    let proposal: RouteProposal
    let onPlace: (Experience) -> Void
    @State private var showsRoute = false

    var body: some View {
        ChatRouteProposalCard(proposal: proposal, onAdopt: { showsRoute = true }, onTapStop: onPlace)
            .sheet(isPresented: $showsRoute) {
                NavigationStack { RouteDetailView(route: proposal.route) }
            }
            .accessibilityIdentifier("companion.message.localRoute")
    }
}

#endif
