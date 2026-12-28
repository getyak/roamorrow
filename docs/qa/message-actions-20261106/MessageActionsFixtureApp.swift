import SwiftUI
import UIKit

/// This entry point belongs only to the isolated QA scheme. It never opens the
/// production application-support path, logs in, or configures a live agent.
@main
struct MessageActionsFixtureApp: App {
    @State private var audio = CompanionAudioSession()
    var body: some Scene {
        WindowGroup {
            Group {
                if ProcessInfo.processInfo.arguments.contains("-voiceFixture") { VoiceMessageActionsFixture() }
                else { MessageActionsFixture() }
            }.environment(ExperienceService()).environment(audio)
                .preferredColorScheme(ProcessInfo.processInfo.arguments.contains("-fixtureDark") ? .dark : nil)
        }
    }
}

@MainActor
private struct MessageActionsFixture: View {
    private static let entryID = UUID(uuidString: "41500000-0000-0000-0000-000000000001")!
    private static let mediaID = UUID(uuidString: "41500000-0000-0000-0000-000000000002")!
    private static let photoID = UUID(uuidString: "41500000-0000-0000-0000-000000000003")!
    private static let audioID = UUID(uuidString: "41500000-0000-0000-0000-000000000004")!
    @State private var entry = CompanionHomeEntry(id: entryID, role: .companion,
        text: "The riverside walk is quiet in the morning.\n\nThe bookshop opens later; check its hours before going.\n\nKeep the afternoon free if it rains.",
        status: .delivered, sourceTitles: ["Fixture source"])
    @Environment(CompanionAudioSession.self) private var audio
    @State private var isActive = true
    @State private var placeOpenCount = 0
    @State private var quote: CompanionQuotedMessage?
    @State private var clipboard: String?
    @State private var mediaOpenCount = 0
    @State private var sourceOpenCount = 0

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                Text("Message actions").font(.headline).padding(.top, 100)
                Button(isActive ? "Deactivate conversation" : "Activate conversation") { isActive.toggle() }
                    .frame(minHeight: 44).accessibilityIdentifier("fixture.toggleActive")
                CompanionMessageRow(entry: entry, isActive: isActive, onRetry: {},
                    onSources: { sourceOpenCount += 1 }, onResearch: { _ in }, onPlace: { _ in },
                    onMedia: { _ in mediaOpenCount += 1 }, onQuote: { quote = $0 },
                    onReaction: toggleReaction, onTranscript: { _, _, _ in false }, onVoiceDraft: { _ in })
                if let quote {
                    Text(quote.text).accessibilityIdentifier("fixture.quote")
                    Text(quote.partIndex.map(String.init) ?? "nil").accessibilityIdentifier("fixture.quote.part")
                    Button("Cancel reply") { self.quote = nil }
                        .frame(minHeight: 44).accessibilityIdentifier("fixture.quote.cancel")
                }
                Button("Inspect clipboard") { clipboard = UIPasteboard.general.string }
                    .frame(minHeight: 44).accessibilityIdentifier("fixture.inspectClipboard")
                if let clipboard { Text(clipboard).accessibilityIdentifier("fixture.clipboard") }
                Text(String(sourceOpenCount)).accessibilityIdentifier("fixture.sources.openCount")
                Color.clear.frame(height: 180).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 16) {
                CompanionMessageRow(entry: mediaEntry, isActive: isActive, onRetry: {}, onSources: {},
                    onResearch: { _ in }, onPlace: { _ in placeOpenCount += 1 },
                    onMedia: { _ in mediaOpenCount += 1 }, onQuote: { quote = $0 },
                    onReaction: { _, _ in }, onTranscript: { _, _, _ in false }, onVoiceDraft: { _ in })
                Text(String(mediaOpenCount)).accessibilityIdentifier("fixture.media.openCount")
                Text(String(placeOpenCount)).accessibilityIdentifier("fixture.map.openCount")
                Text(audio.playingID == Self.audioID ? "playing" : audio.errorMessage == nil ? "idle" : "error")
                    .accessibilityIdentifier("fixture.audio.state")
                }
                Color.clear.frame(height: 400).accessibilityHidden(true)
            }.padding(16)
        }
        .accessibilityIdentifier("fixture.stream")
        .background(CompanionHomeStyle.paper)
        .onChange(of: isActive) { _, active in if !active { audio.stopPlayback() } }
        .onDisappear { audio.stopPlayback() }
    }

    private var mediaEntry: CompanionHomeEntry {
        .init(id: Self.mediaID, role: .user, text: "Attachment controls retain their own gestures.", status: .delivered,
              placeIDs: ["fixture-experience"], attachments: [
                .init(id: Self.mediaID, kind: .file, name: "fixture.txt", mimeType: "text/plain", data: Data("Fixture".utf8)),
                .init(id: Self.photoID, kind: .image, name: "fixture.png", mimeType: "image/png", data: FixtureMedia.photo),
                .init(id: Self.audioID, kind: .audio, name: "silence.wav", mimeType: "audio/wav", data: FixtureMedia.silence,
                      duration: 8, extractedText: "A silent clip retained for playback controls.")
              ])
    }
    private func toggleReaction(part: Int, emoji: String) {
        var reactions = entry.bubbleReactions ?? []
        if let index = reactions.firstIndex(where: { $0.partIndex == part && $0.emoji == emoji }) {
            reactions.remove(at: index)
        } else { reactions.append(.init(partIndex: part, emoji: emoji)) }
        entry.bubbleReactions = reactions
    }
}


@MainActor
private struct VoiceMessageActionsFixture: View {
    @Environment(\.colorScheme) private var appearance
    private static let recordingID = UUID(uuidString: "41500000-0000-0000-0000-000000000010")!
    private static let transcriptID = UUID(uuidString: "41500000-0000-0000-0000-000000000011")!
    @State private var isActive = true
    @State private var attachment = CompanionMediaAttachment(id: recordingID, kind: .audio,
        name: "fixture-recording.wav", mimeType: "audio/wav", data: FixtureMedia.silence, duration: 8)
    private let transcript = CompanionMediaAttachment(id: transcriptID, kind: .audio,
        name: "fixture-transcript.wav", mimeType: "audio/wav", data: FixtureMedia.silence, duration: 8,
        extractedText: "Please keep the original recording with this transcript.")

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Sent voice lifecycle").font(.headline)
                Text(appearance == .dark ? "dark" : "light").accessibilityIdentifier("fixture.appearance")
                CompanionAudioMessage(attachment: attachment, isActive: isActive,
                    recognize: FixtureTranscriptionMetrics.failRecognition, onTranscript: { text in
                        attachment.extractedText = text
                        attachment.transcriptionFailed = text == nil
                        return true
                    }, onOpen: {})
                Text(String(FixtureTranscriptionMetrics.shared.calls)).accessibilityIdentifier("fixture.voice.calls")
                Button(isActive ? "Deactivate conversation" : "Activate conversation") { isActive.toggle() }
                    .frame(minHeight: 44).accessibilityIdentifier("fixture.voice.toggleActive")
                Text(isActive ? "active" : "inactive").accessibilityIdentifier("fixture.voice.active")
                Divider()
                CompanionAudioMessage(attachment: transcript, isActive: isActive,
                    recognize: FixtureTranscriptionMetrics.failRecognition, onTranscript: { _ in false }, onOpen: {})
            }.padding(20)
        }.background(CompanionHomeStyle.paper)
    }
}


@MainActor
private enum FixtureMedia {
    static let photo = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 80)).image { _ in
        UIColor.systemGreen.setFill()
        UIRectFill(CGRect(x: 0, y: 0, width: 120, height: 80))
    }.pngData()!
    // Eight seconds of valid mono PCM silence, generated in this isolated app.
    static let silence: Data = {
        let payloadBytes: UInt32 = 16_000 * 8 * 2
        var bytes = Data("RIFF".utf8)
        bytes.appendLittleEndian(payloadBytes + 36)
        bytes.append(Data("WAVEfmt ".utf8))
        bytes.appendLittleEndian(UInt32(16))
        bytes.appendLittleEndian(UInt16(1))
        bytes.appendLittleEndian(UInt16(1))
        bytes.appendLittleEndian(UInt32(16_000))
        bytes.appendLittleEndian(UInt32(32_000))
        bytes.appendLittleEndian(UInt16(2))
        bytes.appendLittleEndian(UInt16(16))
        bytes.append(Data("data".utf8))
        bytes.appendLittleEndian(payloadBytes)
        bytes.append(Data(count: Int(payloadBytes)))
        return bytes
    }()
}
private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var value = value.littleEndian
        Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) }
    }
}
