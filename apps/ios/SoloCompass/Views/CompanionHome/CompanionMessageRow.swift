import SwiftUI
import UIKit

@MainActor
struct CompanionMessageRow: View {
    let entry: CompanionHomeEntry
    var replyContext: String? = nil
    var isActive = true
    var desktop = false
    var replyNotice: String? = nil
    var showsRetry = true
    let onRetry: () -> Void
    let onSources: () -> Void
    let onPlace: (String) -> Void
    var onChooseSearchArea: () -> Void = {}
    var onRetryLocation: () -> Void = {}
    let onMedia: (CompanionMediaAttachment) -> Void
    let onQuote: (CompanionQuotedMessage) -> Void
    let onReaction: (Int, String) -> Void
    let onTranscript: (UUID, String?) -> Bool
    @Environment(ExperienceService.self) private var experiences
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// When this row first appeared on screen.
    @State private var mountedAt = Date()
    /// Whether the row has finished its entrance.
    @State private var entered = false
    @State private var showsFootprintReplay = false
    private var isUser: Bool { entry.role == .user }
    /// A message that has only just arrived may lift into place. A row the
    /// traveler scrolls back to must not replay the motion — replaying it
    /// under the finger reads as a glitch, not as movement.
    private var animatesEntrance: Bool { entry.createdAt.timeIntervalSince(mountedAt) > -5 }
    private var localAgentName: String? {
        #if targetEnvironment(macCatalyst)
        if !isUser, let raw = entry.agentLoop { return LocalACPAgent(rawValue: raw)?.name }
        #endif
        return nil
    }
    private var parts: [String] {
        if !isUser, entry.nearbyRouteCard?.replacesRouteText == true { return [] }
        let response = isUser
            ? ([entry.text] + (entry.nearbyRequest?.amendments ?? [])).filter { !$0.isEmpty }.joined(separator: "\n\n")
            : (localAgentName == nil ? CompanionHomeAgent.userFacingResponse(entry.text) : entry.text)
        guard !isUser, (entry.attachments ?? []).isEmpty, entry.quotedMessage == nil,
              replyContext == nil, entry.placeID == nil else { return response.isEmpty ? [] : [response] }
        return CompanionReplyLayout.parts(response)
    }
    private var offersRetry: Bool { showsRetry && isUser && (entry.status == .failed || entry.status == .queued) }
    private var hasSources: Bool { !entry.sourceTitles.isEmpty || !entry.mapPlaceIDs.isEmpty }

    var body: some View {
        let prose = self.parts
        let parts = prose.isEmpty ? [""] : prose
        return HStack(alignment: .top, spacing: 8) {
            if isUser { Spacer(minLength: typeSize.isAccessibilitySize ? 8 : 30) }
            VStack(alignment: isUser ? .trailing : .leading, spacing: 3) {
                if let localAgentName {
                    Text(localAgentName)
                        .companionMetadata()
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .padding(.leading, 4)
                        .accessibilityIdentifier("companion.message.agent.\(entry.id)")
                }
                if prose.isEmpty, !isUser {
                    if let card = entry.nearbyRouteCard {
                        // A reply that is entirely a card leaves no prose. Its
                        // controls belong to the card itself: wrapping them in
                        // a bubble made an empty message with a stray label in
                        // it, and dropping them took the reactions and the
                        // quotation away from the traveler. The card keeps its
                        // own shape and still answers to the same menu.
                        let cardText = card.selection?.name ?? ""
                        CompanionMessageActionsView(entryID: entry.id, partIndex: 0, text: cardText,
                            previewQuote: nil, attachmentNames: [], isOutgoing: false, isActive: isActive,
                            desktop: desktop, reactions: entry.reactions(forPart: 0), hasSources: hasSources,
                            showsBubble: false,
                            onQuote: { onQuote(quotation(partIndex: 0, text: cardText)) },
                            onReaction: { onReaction(0, $0) }, onSources: onSources) {
                            trailingContent
                        }
                    } else {
                        trailingContent
                    }
                } else {
                    ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                        let isLast = index == parts.count - 1
                        let selectedText = actionText(part, isLast: isLast)
                        CompanionMessageActionsView(entryID: entry.id, partIndex: index, text: selectedText,
                            previewQuote: isLast ? (entry.quotedMessage?.text ?? replyContext) : nil,
                            attachmentNames: isLast ? (entry.attachments ?? []).map(\.name) : [],
                            isOutgoing: isUser, isActive: isActive, desktop: desktop,
                            reactions: entry.reactions(forPart: index), hasSources: hasSources,
                            onQuote: { onQuote(quotation(partIndex: index, text: selectedText)) },
                            onReaction: { onReaction(index, $0) }, onSources: onSources) {
                            bubbleContent(part: part, index: index, isLast: isLast)
                        }
                    }
                }
                if offersRetry {
                    if desktop { desktopRetry }
                    else { mobileRetry.transition(.opacity) }
                } else if !desktop && isUser && entry.status == .delivered {
                    Text(entry.createdAt, style: .time)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .padding(.trailing, 4)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("companion.message.\(entry.id)")
            if !isUser { Spacer(minLength: typeSize.isAccessibilitySize ? 8 : 30) }
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
        .animation(reduceMotion || desktop ? nil : .easeInOut(duration: 0.18), value: offersRetry)
        // A fresh message lifts into place with a soft spring; nothing moves
        // when Reduce Motion is on.
        .opacity(entered || !animatesEntrance ? 1 : 0)
        .offset(y: entered || !animatesEntrance ? 0 : 8)
        .onAppear {
            guard animatesEntrance else {
                entered = true
                return
            }
            withAnimation(reduceMotion || desktop ? nil : .spring(response: 0.45, dampingFraction: 0.86)) {
                entered = true
            }
        }
    }

    @ViewBuilder
    private func bubbleContent(part: String, index: Int, isLast: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if isLast {
                if let quote = entry.quotedMessage { quoteBlock(quote.text) }
                else if let replyContext { quoteBlock(replyContext) }
                ForEach(entry.attachments ?? []) { attachment in
                    if attachment.kind == .audio {
                        CompanionAudioMessage(attachment: attachment, isActive: isActive,
                            isPreparingReply: isUser && (entry.status == .queued || entry.status == .working),
                            onTranscript: { onTranscript(attachment.id, $0) },
                            onOpen: { onMedia(attachment) })
                    } else {
                        CompanionMediaTile(attachment: attachment) { onMedia(attachment) }
                            .companionMessageControl()
                        if let text = attachment.extractedText, !text.isEmpty {
                            DisclosureGroup {
                                Text(text).font(.subheadline).padding(.top, 8)
                                    .fixedSize(horizontal: false, vertical: true)
                            } label: {
                                Text(companionText("companion.media.extracted", "查看识别文字 · 请核对"))
                                    .frame(minHeight: 44).contentShape(Rectangle())
                            }
                            .font(.footnote).tint(CompanionHomeStyle.ink)
                            .companionMessageControl()
                        }
                    }
                }
            }
            if !part.isEmpty {
                // Long press has one owner: the bubble's native action menu.
                formatted(part).font(.body).lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(index == 0 ? bodyIdentifier : "companion.message.part.\(entry.id).\(index)")
            }
            if isLast { trailingContent }
        }
    }

    @ViewBuilder
    private var trailingContent: some View {
        if !isUser, let reference = entry.researchReference {
            TravelResearchCard(reference: reference).companionMessageControl()
        }
        if !isUser, let replay = entry.footprintReplay,
           let date = replay.dateInCurrentCalendar,
           FootprintRecorder.shared.savedVisitEvidenceScope != nil {
            let title = replay.recent == true
                ? companionText("companion.footprints.openJournal", "查看足迹日志")
                : companionText("companion.footprints.openReplay", "查看当天轨迹")
            Button { showsFootprintReplay = true } label: {
                Label(title, systemImage: "map")
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).companionMessageControl()
            .accessibilityIdentifier("companion.footprints.openReplay")
            .sheet(isPresented: $showsFootprintReplay) {
                FootprintJournalView(date: date, fixedDay: replay.recent != true)
            }
        }
        if !isUser, entry.nearbyRouteCard == nil, let problem = entry.locationProblem {
            if problem == .permission || problem == .accuracy {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                } label: {
                    Label(companionText("companion.location.settings", "打开定位设置"), systemImage: "gear")
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).companionMessageControl()
                .accessibilityIdentifier("companion.location.settings")
            }
            Button(action: onRetryLocation) {
                Label(companionText("companion.location.retry", "重新定位"), systemImage: "location")
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).companionMessageControl()
            .accessibilityIdentifier("companion.location.retry")
        }
        if !isUser, entry.requestsSearchArea == true {
            Button(action: onChooseSearchArea) {
                Label(companionText("companion.nearby.chooseArea", "在地图上选范围"), systemImage: "map")
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).companionMessageControl()
            .accessibilityIdentifier("companion.nearby.chooseArea.\(entry.id)")
        }
        ForEach(entry.nearbyRouteCard == nil ? Array(entry.mapPlaceIDs.prefix(3)) : [], id: \.self) { id in
            if let experience = experiences.getExperience(id: id) {
                Button { onPlace(id) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "mappin.and.ellipse").accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(experience.shortName).font(.body.weight(.medium))
                            Text(companionText("companion.map.showResult", "在地图上看"))
                                .font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.footnote).accessibilityHidden(true)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("companion.message.map.\(entry.id).\(id)")
                .companionMessageControl()
            }
        }
        if !entry.mapPlaceIDs.isEmpty || entry.sourceTitles.contains(where: {
            $0.hasPrefix("本轮网页检索") || $0.hasPrefix("工具返回资料") || AgentPrivateRecordReference(label: $0) != nil
        }) {
            Button(action: onSources) {
                Label(companionText("companion.sources.open", "查看依据"), systemImage: "text.quote")
                    .font(.footnote).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(CompanionHomeStyle.secondaryInk)
            .accessibilityIdentifier("companion.sources.\(entry.id)")
            .companionMessageControl()
        }
    }

    private var mobileRetry: some View {
        let status = entry.status == .queued
            ? companionText("companion.reply.queued", "等待回应")
            : companionText("companion.reply.unavailable", "旅伴暂时没能回复")
        let retry = companionText("companion.desktop.retry", "重试")
        return Button(action: onRetry) {
            HStack(spacing: 6) {
                Image(systemName: entry.status == .queued ? "clock" : "exclamationmark.circle")
                    .foregroundStyle(CompanionHomeStyle.issue)
                    .accessibilityHidden(true)
                Text(status).foregroundStyle(CompanionHomeStyle.secondaryInk)
                Text(retry).fontWeight(.semibold).foregroundStyle(CompanionHomeStyle.accent)
            }
            .font(.caption)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 4)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isActive)
        .accessibilityLabel("\(status). \(retry)")
        .accessibilityHint(replyNotice ?? "")
        .accessibilityIdentifier("companion.retry.\(entry.id)")
    }

    private var desktopRetry: some View {
        let status = companionText("companion.im.retry", "尚未完成 · 重试")
        let title = replyNotice == nil ? companionText("companion.desktop.retry", "重试") : status
        return Button(action: onRetry) {
            Label(title, systemImage: "arrow.clockwise")
                .font(.caption.weight(.medium))
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .padding(.horizontal, 8)
                .frame(minHeight: typeSize.isAccessibilitySize ? 44 : 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isActive)
        .help(replyNotice ?? status)
        .accessibilityLabel(status)
        .accessibilityValue(replyNotice ?? "")
        .accessibilityIdentifier("companion.retry.\(entry.id)")
    }

    private func actionText(_ part: String, isLast: Bool) -> String {
        guard isLast else { return part }
        let spoken = (entry.attachments ?? []).filter { $0.kind == .audio }.compactMap(\.extractedText)
            .filter { !$0.isEmpty && $0 != part }
        return ([part] + spoken).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
    private func quotation(partIndex: Int, text: String) -> CompanionQuotedMessage {
        .init(entryID: entry.id, role: entry.role,
              text: String((text.isEmpty ? (entry.attachments?.first?.name ?? "") : text).prefix(600)), partIndex: partIndex)
    }
    private func quoteBlock(_ text: String) -> some View {
        Text(text).font(.subheadline).lineLimit(3).foregroundStyle(CompanionHomeStyle.secondaryInk)
            .padding(.leading, 10).padding(.vertical, 4)
            .overlay(alignment: .leading) { CompanionHomeStyle.accent.opacity(0.5).frame(width: 2) }
            .accessibilityLabel(companionText("companion.im.quoted", "引用") + "：" + text)
    }
    private var bodyIdentifier: String {
        entry.replyToID.map { "companion.reply-to.\($0)" } ?? "companion.message.body.\(entry.id)"
    }
    private func formatted(_ response: String) -> some View {
        CompanionFormattedMessageText(response: response, isUser: isUser).equatable()
    }
}

/// Value-only inputs let SwiftUI retain parsed text while scroll state changes.
struct CompanionFormattedMessageText: View, Equatable {
    let response: String
    let isUser: Bool
    var body: some View { rendered }

    private var rendered: Text {
        guard !isUser else { return Text(response) }
        guard var formatted = try? AttributedString(markdown: response,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return Text(response) }
        let ranges = formatted.runs.compactMap { $0.link == nil ? nil : $0.range }
        for range in ranges { formatted[range].link = nil }
        return Text(formatted)
    }
}
