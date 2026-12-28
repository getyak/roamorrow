import SwiftUI
import QuickLook
import ImageIO
import UniformTypeIdentifiers

@MainActor
struct CompanionMediaTile: View {
    let attachment: CompanionMediaAttachment
    var compact = false
    let onOpen: () -> Void
    @Environment(CompanionAudioSession.self) private var audio
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if attachment.kind == .image, let data = attachment.data {
                Button(action: onOpen) {
                    CompanionPhotoThumbnail(data: data, compact: compact)
                        .id(attachment.id)
                        .clipShape(RoundedRectangle(cornerRadius: 15))
                }.buttonStyle(.plain)
                    .accessibilityIdentifier("companion.media.\(attachment.id)")
                    .accessibilityLabel(companionText("companion.media.openPhoto", "查看照片") + "，" + attachment.name)
            } else if attachment.kind == .audio {
                audioTile
            } else {
                Button(action: onOpen) {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: attachment.kind == .place ? "mappin.and.ellipse" : "doc.text")
                            .font(compact ? .body : .title3).frame(width: compact ? 20 : 32).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(attachment.place?.name ?? attachment.name).font((compact ? Font.subheadline : .body).weight(.medium))
                                .lineLimit(compact ? 2 : nil)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(attachment.kind == .place
                                ? companionText("companion.media.selectedPlace", "地图地点 · 查看详情")
                                : ByteCountFormatter.string(fromByteCount: Int64(attachment.byteCount), countStyle: .file))
                                .font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk).lineLimit(compact ? 1 : nil)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.footnote).accessibilityHidden(true)
                    }.padding(12).frame(minHeight: 60).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier("companion.media.\(attachment.id)")
                    .background(CompanionHomeStyle.paper.opacity(0.75), in: RoundedRectangle(cornerRadius: 15))
            }
        }
    }

    private var audioTile: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { audio.togglePlayback(attachment) } label: {
                HStack(spacing: 9) {
                    Image(systemName: audio.playingID == attachment.id ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .offset(x: audio.playingID == attachment.id ? 0 : 1)
                        .frame(width: 34, height: 34).foregroundStyle(CompanionHomeStyle.paper)
                        .background(CompanionHomeStyle.ink, in: Circle())
                    if let samples = attachment.samples, !samples.isEmpty, !typeSize.isAccessibilitySize {
                        CompanionWaveform(samples: samples, progress: playback)
                            .frame(maxWidth: .infinity).frame(height: 32).accessibilityHidden(true)
                    } else {
                        Text(companionText("companion.media.voice", "语音消息")).font(.subheadline)
                        Spacer(minLength: 0)
                    }
                    Text(Self.duration((attachment.duration ?? 0) * (playback > 0 ? playback : 1)))
                        .font(.subheadline.monospacedDigit().weight(.medium)).fixedSize()
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(audio.isRecording)
                .accessibilityLabel((audio.playingID == attachment.id
                    ? companionText("companion.media.pause", "暂停语音") : companionText("companion.media.play", "播放语音"))
                    + "，" + Self.duration(attachment.duration ?? 0))
                .accessibilityIdentifier("companion.audio.play.\(attachment.id)")
            if audio.playbackAttachmentID == attachment.id && (typeSize.isAccessibilitySize || attachment.samples?.isEmpty != false) {
                ProgressView(value: audio.playbackProgress).tint(CompanionHomeStyle.accent)
                    .accessibilityLabel(companionText("companion.media.playbackProgress", "播放进度"))
            }
            if !compact {
                Button(action: onOpen) {
                    Text(companionText("companion.media.audioDetails", "查看原件与文字")).font(.footnote)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityIdentifier("companion.audio.details.\(attachment.id)")
            }
        }.padding(.horizontal, compact ? 0 : 10)
    }
    private var playback: Double {
        audio.playbackAttachmentID == attachment.id ? audio.playbackProgress : 0
    }
    static func duration(_ value: Double) -> String {
        let seconds = Int(max(0, value.isFinite ? value : 0).rounded())
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

private struct CompanionWaveform: View {
    let samples: [Float]
    let progress: Double

    var body: some View {
        Canvas { context, size in
            let count = min(samples.count, max(1, Int(size.width / 4.5)))
            guard count > 0, let peak = samples.max() else { return }
            let step = size.width / CGFloat(count)
            let width = min(3, step * 0.62)
            for index in 0..<count {
                let lower = index * samples.count / count
                let upper = (index + 1) * samples.count / count
                let level = (samples[lower..<upper].max() ?? 0) / max(peak, 0.015)
                let height = max(3, CGFloat(sqrt(level)) * size.height)
                let bar = CGRect(x: (CGFloat(index) + 0.5) * step - width / 2, y: (size.height - height) / 2,
                                 width: width, height: height)
                let played = Double(index) < progress * Double(count)
                let opacity = played ? 1.0 : progress == 0 ? 0.72 : 0.3
                context.fill(Path(roundedRect: bar, cornerRadius: width / 2),
                             with: .color(CompanionHomeStyle.ink.opacity(opacity)))
            }
        }
    }
}

@MainActor
struct CompanionMediaPreview: View {
    let attachment: CompanionMediaAttachment
    @Environment(\.dismiss) private var dismiss
    @State private var fileURL: URL?
    @State private var failure = false
    var body: some View {
        NavigationStack {
            Group {
                if attachment.kind == .audio {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            CompanionMediaTile(attachment: attachment, compact: true, onOpen: {})
                            if let text = attachment.extractedText, !text.isEmpty {
                                Text(companionText("companion.media.transcript", "语音转写 · 请核对")).font(.headline)
                                Text(text).font(.body).textSelection(.enabled)
                            } else {
                                Text(companionText("companion.media.audioNotTranscribed", "原始录音已保留。这条消息未附转写文字。"))
                                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                            }
                        }.padding(20)
                    }
                } else if let fileURL {
                    CompanionQuickLook(url: fileURL)
                } else if failure {
                    ContentUnavailableView(companionText("companion.media.previewFailed", "暂时无法预览"), systemImage: "doc.questionmark")
                } else { ProgressView() }
            }
            .navigationTitle(attachment.name).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(companionText("companion.done", "完成")) { dismiss() }
                }
                if let fileURL {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: fileURL) { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel(companionText("companion.media.shareOriginal", "分享原件"))
                    }
                }
            }
        }
        .task {
            do {
                guard let data = attachment.data else { throw CocoaError(.fileReadCorruptFile) }
                let ext = UTType(mimeType: attachment.mimeType)?.preferredFilenameExtension ?? "bin"
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("companion-preview-\(UUID())")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appendingPathComponent("media.\(ext)")
                try data.write(to: url, options: .completeFileProtectionUntilFirstUserAuthentication)
                fileURL = url
            } catch { failure = true }
        }
        .onDisappear {
            if let fileURL { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        }
    }
}

private struct CompanionQuickLook: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController(); controller.dataSource = context.coordinator; return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

/// A measured message need not be on screen. Keep only the aspect ratio
/// offscreen, and keep compressed bytes in the existing attachment.
private struct CompanionPhotoThumbnail: View {
    let data: Data
    let compact: Bool
    @State private var aspect: CGFloat?
    @State private var isNearViewport = false
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        CompanionHomeStyle.composerSurface
            .aspectRatio(aspect ?? 1.5, contentMode: .fit)
            .frame(maxWidth: compact ? 150 : 360, maxHeight: compact ? 100 : 270)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFit() }
                else if failed { Image(systemName: "photo.badge.exclamationmark") }
                else if isNearViewport { ProgressView() }
            }
            .onGeometryChange(for: Bool.self) { proxy in
                CompanionPhotoDecoder.shouldLoad(size: proxy.size, viewport: proxy.bounds(of: .scrollView))
            } action: { isNearViewport = $0 }
            .task {
                let ratio = await CompanionPhotoDecoder.shared.aspect(of: data)
                if !Task.isCancelled { aspect = ratio }
            }
            .task(id: isNearViewport) {
                guard isNearViewport else { image = nil; return }
                guard image == nil, !failed else { return }
                let thumbnail = await CompanionPhotoDecoder.shared.thumbnail(data, compact: compact)
                guard !Task.isCancelled else { return }
                image = thumbnail
                failed = thumbnail == nil
            }
            .onDisappear { image = nil }
    }
}

/// Serialize ImageIO work away from the main actor. A queued operation
/// checks cancellation before allocating pixels and holds no shared cache.
actor CompanionPhotoDecoder {
    static let shared = CompanionPhotoDecoder()

    static func shouldLoad(size: CGSize, viewport: CGRect?) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        guard let viewport else { return true }
        return viewport.insetBy(dx: -60, dy: -60).intersects(CGRect(origin: .zero, size: size))
    }

    func aspect(of data: Data) -> CGFloat? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = info[kCGImagePropertyPixelHeight] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0 else { return nil }
        let rotated = (5...8).contains((info[kCGImagePropertyOrientation] as? Int) ?? 1)
        let ratio = CGFloat(width.doubleValue / height.doubleValue)
        return min(3, max(0.4, rotated ? 1 / ratio : ratio))
    }

    func thumbnail(_ data: Data, compact: Bool) -> UIImage? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: compact ? 450 : 1_080,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}
