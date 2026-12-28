import SwiftUI
import UIKit

@MainActor
struct CompanionMessageRow: View {
    let entry: CompanionHomeEntry
    var position: CompanionNearbySearch.PositionReply?
    var replyContext: String? = nil
    var isActive = true
    var desktop = false
    var replyNotice: String? = nil
    var showsRetry = true
    var retryBusy = false
    let onRetry: () -> Void
    let onSources: () -> Void
    let onResearch: (TravelResearchReference) -> Void
    let onPlace: (String) -> Void
    var onChooseSearchArea: () -> Void = {}
    var onRetryLocation: () -> Void = {}
    let onMedia: (CompanionMediaAttachment) -> Void
    let onQuote: (CompanionQuotedMessage) -> Void
    let onReaction: (Int, String) -> Void
    let onTranscript: (UUID, CompanionRecognition, String?) -> Bool
    let onVoiceDraft: (String) -> Void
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
        let response = isUser
            ? ([entry.text] + (entry.nearbyRequest?.amendments ?? [])).filter { !$0.isEmpty }.joined(separator: "\n\n")
            : entry.text
        guard !isUser, (entry.attachments ?? []).isEmpty, entry.quotedMessage == nil,
              replyContext == nil, entry.placeID == nil else { return response.isEmpty ? [] : [response] }
        return CompanionReplyLayout.parts(response)
    }
    private var offersRetry: Bool { showsRetry && isUser && (entry.status == .failed || entry.status == .queued) }
    private var hasSources: Bool { !entry.sourceTitles.isEmpty || !entry.mapPlaceIDs.isEmpty }

    var body: some View {
        let prose = self.parts
        let names = placeNames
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
                            bubbleContent(part: part, index: index, isLast: isLast, names: names)
                        }
                    }
                }
                if offersRetry {
                    retryButton.transition(.opacity)
                } else if let replyNotice {
                    statusLabel(replyNotice)
                        .padding(.vertical, 6)
                        .accessibilityIdentifier("companion.notice.\(entry.id)")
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
    private func bubbleContent(part: String, index: Int, isLast: Bool, names: [CompanionPlaceLinks.Name]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if isLast {
                if let quote = entry.quotedMessage { quoteBlock(quote.text) }
                else if let replyContext { quoteBlock(replyContext) }
                ForEach(entry.attachments ?? []) { attachment in
                    if attachment.kind == .audio {
                        CompanionAudioMessage(messageID: entry.id, attachment: attachment, isActive: isActive,
                            isPreparingReply: isUser && (entry.status == .queued || entry.status == .working),
                            onTranscript: { onTranscript(attachment.id, $0, $1) }, onDraft: onVoiceDraft,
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
            if index == 0, let position, position.showsFallback {
                Text(verbatim: position.text)
                    .privacySensitive()
                    .accessibilityIdentifier("companion.position.label")
            }
            if !part.isEmpty {
                // Long press has one owner: the bubble's native action menu.
                CompanionFormattedMessageText(response: part, isUser: isUser,
                    sources: entry.sourceTitles, places: names).equatable()
                    .environment(\.openURL, OpenURLAction { url in
                        guard url.scheme == "roamorrow-mention" else {
                            openURL(url)
                            return .handled
                        }
                        guard isActive, let index = names.indices.first(where: { CompanionPlaceLinks.url($0) == url })
                        else { return .discarded }
                        onPlace(names[index].id)
                        return .handled
                    })
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(index == 0 ? bodyIdentifier : "companion.message.part.\(entry.id).\(index)")
            }
            if isLast { trailingContent }
        }
    }

    @ViewBuilder
    private var trailingContent: some View {
        if let position {
            CompanionRequestedLocationMap(preview: position.preview, publicArea: nil)
                .clipShape(.rect(cornerRadius: 12))
                .accessibilityIdentifier("companion.position.map")
        }
        if !isUser, let reference = entry.researchReference {
            TravelResearchCard(reference: reference, onOpen: onResearch).companionMessageControl()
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
        ForEach(entry.nearbyRouteCard == nil ? Array(unlinkedPlaces.prefix(3)) : [], id: \.self) { id in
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
            CompanionSourceLink.url(in: $0) != nil || AgentPrivateRecordReference(label: $0) != nil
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

    private func statusLabel(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: entry.status == .queued ? "clock" : "exclamationmark.circle")
                .foregroundStyle(CompanionHomeStyle.issue)
                .accessibilityHidden(true)
            Text(message)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote)
    }

    private var retryButton: some View {
        let status = replyNotice ?? (entry.status == .queued
            ? companionText("companion.reply.queued", "等待回应")
            : companionText("companion.reply.unavailable", "旅伴暂时没能回复"))
        let retry = companionText("companion.desktop.retry", "重试")
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        return Button(action: onRetry) {
            layout {
                statusLabel(status)
                Label(retry, systemImage: "arrow.clockwise")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .fixedSize()
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .frame(minHeight: desktop && !typeSize.isAccessibilitySize ? 30 : 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isActive || retryBusy)
        .accessibilityLabel(status)
        .accessibilityValue(retry)
        .accessibilityIdentifier("companion.retry.\(entry.id)")
    }

    private func actionText(_ part: String, isLast: Bool) -> String {
        guard isLast else { return part }
        let spoken = (entry.attachments ?? []).filter { $0.kind == .audio }.compactMap(\.extractedText)
            .filter { !$0.isEmpty && $0 != part }
        return ([part] + spoken).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
    private func quotation(partIndex: Int, text: String) -> CompanionQuotedMessage {
        return .init(entryID: entry.id, role: entry.role,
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
    private var placeNames: [CompanionPlaceLinks.Name] {
        guard !isUser else { return [] }
        var names = (entry.mapPlaces ?? []).filter { place in
            place.isValid && (place.provider != nil || experiences.getExperience(id: place.id)?.coordinate != nil)
        }.map { CompanionPlaceLinks.Name(id: $0.id, name: $0.name) }
        for id in entry.mapPlaceIDs where !names.contains(where: { $0.id == id }) {
            guard let place = experiences.getExperience(id: id), place.coordinate != nil else { continue }
            for name in Set([place.title, place.shortName, place.location.placeNameLocal].compactMap { $0 }) {
                names.append(.init(id: id, name: name))
            }
        }
        return names
    }

    private var unlinkedPlaces: [String] {
        let ids = entry.mapPlaceIDs.filter { id in entry.mapPlaces?.contains(where: { $0.id == id }) != true }
        guard !ids.isEmpty else { return [] }
        let names = placeNames
        let parsed = CompanionMarkdown(entry.text, sources: entry.sourceTitles, places: names)
        let linked = Set(parsed.mentions.map { names[$0].id })
        return ids.filter { !linked.contains($0) }
    }
}

/// The first line is a translated label. Only the separate tool-provided URL
/// can authorize a link in the assistant's Markdown.
enum CompanionSourceLink {
    static func url(in label: String) -> URL? {
        guard let separator = label.lastIndex(of: "\n") else { return nil }
        return webURL(String(label[label.index(after: separator)...]))
    }

    static func webURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              url.user == nil, url.password == nil, url.host?.isEmpty == false else { return nil }
        return url
    }
}

/// Map destinations are generated here, after source URL validation. A model
/// cannot supply a deep link or use a place ID from another message.
enum CompanionPlaceLinks {
    struct Name: Hashable {
        let id: String
        let name: String
    }

    static func url(_ index: Int) -> URL {
        URL(string: "roamorrow-mention://place/\(index)")!
    }

    static func mentioned(in text: String, candidates: [CompanionMapPlace]) -> [CompanionMapPlace] {
        let places = candidates.filter(\.isValid)
        guard !places.isEmpty else { return [] }
        let names = places.map { Name(id: $0.id, name: $0.name) }
        return CompanionMarkdown(text, places: names).mentions.map { places[$0] }
    }

    /// Match rendered text, including Markdown emphasis. Longer names take
    /// precedence, and duplicate branch names never resolve by array order.
    @discardableResult
    static func apply(to value: inout AttributedString, names: [Name]) -> [Int] {
        guard !names.isEmpty else { return [] }
        let text = String(value.characters)
        let groups = Dictionary(grouping: names.indices, by: { names[$0].name.lowercased() })
        var occupied: [Range<String.Index>] = []
        var hits: [(String.Index, Int)] = []
        for name in groups.keys.sorted(by: { $0.count > $1.count }) where !name.isEmpty {
            guard let indices = groups[name], let index = indices.first else { continue }
            let unique = indices.allSatisfy { names[$0].id == names[index].id }
            var start = text.startIndex
            while let range = text.range(of: name, options: .caseInsensitive, range: start..<text.endIndex) {
                start = range.upperBound
                guard !range.isEmpty else { break }
                guard !occupied.contains(where: { $0.overlaps(range) }),
                      !splitsWord(in: text, at: range.lowerBound), !splitsWord(in: text, at: range.upperBound),
                      let span = Range(range, in: value) else { continue }
                occupied.append(range)
                guard unique, !value[span].runs.contains(where: {
                    $0.link != nil || $0.inlinePresentationIntent?.contains(.code) == true
                }) else { continue }
                value[span].link = url(index)
                value[span].underlineStyle = .init(pattern: .solid, color: CompanionHomeStyle.accent.opacity(0.5))
                hits.append((range.lowerBound, index))
            }
        }
        var seen = Set<String>()
        return hits.sorted { $0.0 < $1.0 }.compactMap { seen.insert(names[$0.1].id).inserted ? $0.1 : nil }
    }

    // Chinese prose may touch a Latin name without a separating space.
    private static func splitsWord(in text: String, at index: String.Index) -> Bool {
        guard index > text.startIndex, index < text.endIndex else { return false }
        func word(_ character: Character) -> Bool {
            character.isNumber || (character.isLetter && (character.isUppercase || character.isLowercase))
        }
        return word(text[text.index(before: index)]) && word(text[index])
    }
}
