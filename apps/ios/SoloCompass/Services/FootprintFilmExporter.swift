import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation

enum FootprintFilmExportProgress: Sendable {
    case preparing
    case writing(progress: Double, written: Int, total: Int)
}

struct FootprintFilmExportResult: Sendable {
    let url: URL
    let directory: URL
    let frameCount: Int
    let duration: Double
    let width: Int
    let height: Int
    let fps: Int
    let fileSize: Int64
    let firstFrameSeconds: Double
    let totalSeconds: Double
    let peakFootprintBytes: UInt64
    let thermalState: Int
}

enum FootprintFilmExportError: LocalizedError, Sendable {
    case cancelled
    case writerFailed(String)
    case pixelBufferUnavailable
    case appendFailed
    case invalidOutput(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: "Export cancelled"
        case .writerFailed(let reason): "Writer failed: \(reason)"
        case .pixelBufferUnavailable: "Pixel buffer unavailable"
        case .appendFailed: "Frame append failed"
        case .invalidOutput(let reason): "Invalid output: \(reason)"
        }
    }
}

private final class FootprintFilmExportSession: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

enum FootprintFilmExporter {
    static let width = 1080
    static let height = 1920
    static let fps = 30

    static func export(plan: FootprintFilmPlan, outputDirectory: URL? = nil,
                       progress: @escaping @Sendable (FootprintFilmExportProgress) -> Void) async throws -> FootprintFilmExportResult {
        let started = Date()
        purgeStaleExports()
        let session = FootprintFilmExportSession()
        let directory = outputDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("roamorrow-film-\(UUID().uuidString)", isDirectory: true)
        let createdOwnDirectory = outputDirectory == nil
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Roamorrow-day-film.mp4")
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
        do {
            let result = try await withTaskCancellationHandler {
                try await run(plan: plan, url: url, directory: directory, createdOwnDirectory: createdOwnDirectory,
                              started: started, session: session, progress: progress)
            } onCancel: {
                session.cancel()
            }
            return result
        } catch {
            try? FileManager.default.removeItem(at: url)
            if createdOwnDirectory { try? FileManager.default.removeItem(at: directory) }
            if error is CancellationError || session.isCancelled {
                throw FootprintFilmExportError.cancelled
            }
            throw error
        }
    }

    private static func run(plan: FootprintFilmPlan, url: URL, directory: URL, createdOwnDirectory: Bool,
                            started: Date, session: FootprintFilmExportSession,
                            progress: @escaping @Sendable (FootprintFilmExportProgress) -> Void) async throws -> FootprintFilmExportResult {
        let totalFrames = plan.totalFrames
        guard totalFrames > 0 else { throw FootprintFilmExportError.invalidOutput("no frames") }
        progress(.preparing)
        let renderer = FootprintFilmRenderer(plan: plan)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        writer.metadata = []
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: 8_000_000,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoMaxKeyFrameIntervalKey: 30,
            AVVideoExpectedSourceFrameRateKey: 30,
            AVVideoAllowFrameReorderingKey: false
        ]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: compression
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let sourceAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: sourceAttributes)
        guard writer.canAdd(input) else { throw FootprintFilmExportError.writerFailed("input rejected") }
        writer.add(input)
        guard writer.startWriting() else {
            throw FootprintFilmExportError.writerFailed(writer.error?.localizedDescription ?? "startWriting")
        }
        writer.startSession(atSourceTime: .zero)

        var firstFrameSeconds: Double?
        var peakBytes: UInt64 = 0
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        for index in 0..<totalFrames {
            if session.isCancelled || Task.isCancelled {
                writer.cancelWriting()
                throw FootprintFilmExportError.cancelled
            }
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed {
                    throw FootprintFilmExportError.writerFailed(writer.error?.localizedDescription ?? "writer failed")
                }
                if session.isCancelled || Task.isCancelled {
                    writer.cancelWriting()
                    throw FootprintFilmExportError.cancelled
                }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            guard let pool = adaptor.pixelBufferPool else { throw FootprintFilmExportError.pixelBufferUnavailable }
            var bufferOut: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &bufferOut)
            guard status == kCVReturnSuccess, let buffer = bufferOut else {
                throw FootprintFilmExportError.pixelBufferUnavailable
            }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else {
                throw FootprintFilmExportError.pixelBufferUnavailable
            }
            let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
            guard let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo) else {
                throw FootprintFilmExportError.pixelBufferUnavailable
            }
            renderer.draw(frame: index, into: ctx, pixelSize: CGSize(width: width, height: height))
            if index == 0 {
                firstFrameSeconds = Date().timeIntervalSince(started)
            }
            if index % 4 == 0 {
                peakBytes = max(peakBytes, FootprintFilmExporter.currentFootprintBytes())
            }
            let presentation = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(plan.fps))
            if !adaptor.append(buffer, withPresentationTime: presentation) {
                throw FootprintFilmExportError.appendFailed
            }
            progress(.writing(progress: Double(index + 1) / Double(totalFrames), written: index + 1, total: totalFrames))
            if index % 8 == 0 {
                // Yield so UI tasks stay responsive without flooding the run loop.
                await Task.yield()
            }
        }
        input.markAsFinished()
        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        if session.isCancelled || Task.isCancelled {
            try? FileManager.default.removeItem(at: url)
            if createdOwnDirectory { try? FileManager.default.removeItem(at: directory) }
            throw FootprintFilmExportError.cancelled
        }
        guard writer.status == .completed else {
            throw FootprintFilmExportError.writerFailed(writer.error?.localizedDescription ?? "status \(writer.status.rawValue)")
        }
        try? stripMovieTimeMetadata(at: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else { throw FootprintFilmExportError.invalidOutput("empty file") }
        let asset = AVURLAsset(url: url)
        let assetDuration = try await asset.load(.duration)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let playable = try await asset.load(.isPlayable)
        guard playable, videoTracks.count == 1, audioTracks.isEmpty else {
            throw FootprintFilmExportError.invalidOutput("unexpected tracks")
        }
        let track = videoTracks[0]
        let naturalSize = try await track.load(.naturalSize)
        let timeRange = try await track.load(.timeRange)
        let seconds = assetDuration.seconds
        let expected = Double(totalFrames) / Double(plan.fps)
        guard Int(naturalSize.width.rounded()) == width, Int(naturalSize.height.rounded()) == height,
              abs(seconds - expected) <= 0.02, abs(timeRange.duration.seconds - expected) <= 0.03 else {
            throw FootprintFilmExportError.invalidOutput("bad geometry or duration")
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let probeTime = CMTime(value: CMTimeValue(max(0, totalFrames / 2)), timescale: CMTimeScale(plan.fps))
        _ = try await generator.image(at: probeTime)
        peakBytes = max(peakBytes, FootprintFilmExporter.currentFootprintBytes())
        let totalSeconds = Date().timeIntervalSince(started)
        return FootprintFilmExportResult(
            url: url, directory: directory, frameCount: totalFrames, duration: seconds,
            width: width, height: height, fps: plan.fps, fileSize: fileSize,
            firstFrameSeconds: firstFrameSeconds ?? totalSeconds, totalSeconds: totalSeconds,
            peakFootprintBytes: peakBytes, thermalState: ProcessInfo.processInfo.thermalState.rawValue)
    }

    /// Clears movie/header creation and modification times so a shared file
    /// carries only export-neutral container metadata.
    static func stripMovieTimeMetadata(at url: URL) throws {
        var data = try Data(contentsOf: url)
        var changed = false
        func readUInt32(_ offset: Int) -> UInt32? {
            guard offset >= 0, offset + 4 <= data.count else { return nil }
            return data.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                return (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
                    | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
            }
        }
        func readUInt64(_ offset: Int) -> UInt64? {
            guard let high = readUInt32(offset), let low = readUInt32(offset + 4) else { return nil }
            return (UInt64(high) << 32) | UInt64(low)
        }
        func zero(_ offset: Int, _ count: Int) {
            guard offset >= 0, offset + count <= data.count else { return }
            data.replaceSubrange(offset..<(offset + count), with: [UInt8](repeating: 0, count: count))
            changed = true
        }
        func walk(_ start: Int, _ end: Int) {
            var pos = start
            while pos + 8 <= end {
                guard let size32 = readUInt32(pos), let type = String(data: data[(pos + 4)..<(pos + 8)], encoding: .ascii) else { break }
                var header = 8
                var size = Int(size32)
                if size32 == 1 {
                    guard let large = readUInt64(pos + 8) else { break }
                    size = Int(large)
                    header = 16
                } else if size32 == 0 {
                    size = end - pos
                }
                guard size >= header, pos + size <= end else { break }
                if ["moov", "trak", "mdia", "minf", "stbl", "edts"].contains(type) {
                    walk(pos + header, pos + size)
                } else if ["mvhd", "tkhd", "mdhd"].contains(type), pos + header + 4 <= end {
                    let version = data[pos + header]
                    let timeStart = pos + header + 4
                    let bytes = version == 1 ? 16 : 8
                    if timeStart + bytes <= pos + size {
                        zero(timeStart, bytes)
                    }
                } else if type == "udta" {
                    let payloadStart = pos + header
                    let payloadEnd = pos + size
                    if payloadEnd > payloadStart {
                        // Leave other user data untouched; AVAssetWriter writes none here.
                    }
                }
                pos += size
            }
        }
        walk(0, data.count)
        if changed {
            try data.write(to: url, options: .atomic)
        }
    }

    /// Removes abandoned export folders older than fifteen minutes so a
    /// suspended share or crash cannot keep private frames on disk.
    static func purgeStaleExports() {
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(at: manager.temporaryDirectory,
                                                             includingPropertiesForKeys: [.contentModificationDateKey],
                                                             options: [.skipsHiddenFiles]) else { return }
        let cutoff = Date().addingTimeInterval(-15 * 60)
        for entry in entries where entry.lastPathComponent.hasPrefix("roamorrow-film-") {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < cutoff {
                try? manager.removeItem(at: entry)
            }
        }
    }

    static func currentFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                withUnsafeMutablePointer(to: &count) { countPointer in
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, countPointer)
                }
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    static func removeExport(at url: URL, directory: URL? = nil) {
        try? FileManager.default.removeItem(at: url)
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }
}
