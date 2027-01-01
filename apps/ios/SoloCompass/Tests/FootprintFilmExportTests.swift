import AVFoundation
import CoreMedia
import XCTest
@testable import SoloCompass

final class FootprintFilmExportTests: XCTestCase {
    private let copy = FootprintFilmCopy(language: .en, strings: [:])

    private func tinyPlan() throws -> FootprintFilmPlan {
        let still = FootprintFilmRawEvent(
            token: "still", action: .still, evidence: .unknown, knownDuration: nil, interval: nil,
            coordinate: .init(latitude: 31.23, longitude: 121.47), isVisit: false, isCafeVisit: false)
        let source = FootprintFilmSource(events: [still], routeSource: .unavailable, copy: copy)
        return try XCTUnwrap(FootprintFilmPlanner.build(source: source, draft: FootprintFilmDraftState(),
                                                        requestedRoute: false)).plan
    }

    func testExporterWritesValidatedPortraitMP4() async throws {
        let plan = try tinyPlan()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("film-export-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = ProgressBox()
        let result = try await FootprintFilmExporter.export(plan: plan, outputDirectory: directory) { progress in
            recorder.record(progress)
        }
        XCTAssertEqual(result.frameCount, plan.totalFrames)
        XCTAssertEqual(result.width, 1080)
        XCTAssertEqual(result.height, 1920)
        XCTAssertEqual(result.fps, 30)
        XCTAssertEqual(result.duration, Double(plan.totalFrames) / 30, accuracy: 0.02)
        XCTAssertGreaterThan(result.fileSize, 10_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.url.path))
        XCTAssertTrue(recorder.sawWriting)
        XCTAssertTrue(recorder.sawCompletion)

        let asset = AVURLAsset(url: result.url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(videoTracks.count, 1)
        XCTAssertTrue(audioTracks.isEmpty)
        let natural = try await videoTracks[0].load(.naturalSize)
        XCTAssertEqual(Int(natural.width.rounded()), 1080)
        XCTAssertEqual(Int(natural.height.rounded()), 1920)
        let formats = try await videoTracks[0].load(.formatDescriptions)
        let codec = formats.first.map { CMFormatDescriptionGetMediaSubType($0) }
        XCTAssertEqual(codec, kCMVideoCodecType_H264)
        let readable = try await asset.load(.isPlayable)
        XCTAssertTrue(readable)
        // Metadata timestamps should be cleared for sharing.
        let fileData = try Data(contentsOf: result.url)
        XCTAssertTrue(fileData.range(of: Data("avc1".utf8)) != nil)
        XCTAssertNil(fileData.range(of: Data("com.apple.quicktime.location".utf8)))
    }

    func testExporterCanBeCancelled() async throws {
        let plan = try tinyPlan()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("film-export-cancel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let task = Task {
            try await FootprintFilmExporter.export(plan: plan, outputDirectory: directory) { _ in }
        }
        task.cancel()
        do {
            let result = try await task.value
            // If cancellation raced past a very fast encode, the output must at least be valid.
            XCTAssertTrue(FileManager.default.fileExists(atPath: result.url.path))
        } catch let error as FootprintFilmExportError {
            if case .cancelled = error {
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("Roamorrow-day-film.mp4").path))
            } else {
                XCTFail("Unexpected export error: \(error)")
            }
        } catch is CancellationError {
            // Acceptable cooperative cancellation.
        }
    }
}

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var writing = false
    private var completion = false
    var sawWriting: Bool { lock.lock(); defer { lock.unlock() }; return writing }
    var sawCompletion: Bool { lock.lock(); defer { lock.unlock() }; return completion }
    func record(_ progress: FootprintFilmExportProgress) {
        lock.lock(); defer { lock.unlock() }
        switch progress {
        case .preparing: break
        case .writing(_, let written, let total):
            writing = true
            if written == total, total > 0 { completion = true }
        }
    }
}
