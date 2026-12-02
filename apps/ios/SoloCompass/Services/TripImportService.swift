import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

@MainActor
enum TripImportService {
    private struct File: Sendable {
        let name: String
        let data: Data
        let type: UTType
        let isAudio: Bool
    }

    static func transcribe(_ urls: [URL], using gateway: TravelGatewayClient, isCurrent: () -> Bool) async throws -> ImportedTrip {
        var sources: [TripImportSource] = []
        var unread: [String] = []
        var partial: [String] = []
        let transcriber = CompanionAudioTranscriber()
        for (index, url) in urls.enumerated() {
            try check(isCurrent)
            let name = String(url.lastPathComponent.prefix(190))
            do {
                let file = try await Task.detached(priority: .userInitiated) { try read(url, name: name) }.value
                try check(isCurrent)
                let result: (text: String?, partial: Bool)
                if file.isAudio {
                    let attachment = CompanionMediaAttachment(kind: .audio, name: name,
                        mimeType: file.type.preferredMIMEType ?? "application/octet-stream", data: file.data)
                    result = (try await transcriber.transcribe(attachment), false)
                } else {
                    let local = await Task.detached(priority: .userInitiated) { readContent(file) }.value
                    try check(isCurrent)
                    if let text = local.text, !local.partial {
                        result = (text, false)
                    } else {
                        do {
                            let remote = try await gateway.readItineraryDocument(file.data, filename: file.name)
                            if let text = remote.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                result = remote
                            } else {
                                result = local
                            }
                        } catch {
                            try check(isCurrent)
                            if local.text != nil { result = local } else { throw error }
                        }
                    }
                }
                try check(isCurrent)
                guard let text = result.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                    unread.append(name)
                    continue
                }
                let bounded = String(decoding: text.utf8.prefix(95_996), as: UTF8.self)
                if result.partial || bounded != text { partial.append(name) }
                sources.append(.init(id: "S\(index + 1)", name: name, text: bounded))
            } catch {
                try check(isCurrent)
                if (error as? TravelGatewayClient.Failure)?.code == "rate_limited" { throw error }
                unread.append(name)
            }
        }
        guard !sources.isEmpty else { throw TripImportMarkdown.Failure.noReadableFiles }
        try check(isCurrent)
        let markdown = try await gateway.transcribeItinerary(sources)
        try check(isCurrent)
        var trip = try TripImportMarkdown.parse(markdown, sources: sources)
        trip.unreadFiles = unread
        trip.partialFiles = partial
        return trip
    }

    private static func check(_ isCurrent: () -> Bool) throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
    }

    nonisolated private static func read(_ url: URL, name: String) throws -> File {
        let allowed = url.startAccessingSecurityScopedResource()
        defer { if allowed { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize, (1...32 * 1_024 * 1_024).contains(size) else {
            throw CompanionMediaPreparation.Failure.invalidFile
        }
        let data = try Data(contentsOf: url)
        guard (1...32 * 1_024 * 1_024).contains(data.count) else { throw CompanionMediaPreparation.Failure.tooLarge }
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        return File(name: name, data: data, type: type, isAudio: type.conforms(to: .audio))
    }

    nonisolated private static func readContent(_ file: File) -> (text: String?, partial: Bool) {
        if file.data.starts(with: Data("%PDF-".utf8)) || file.type.conforms(to: .pdf),
           let document = PDFDocument(data: file.data) {
            guard !document.isLocked else { return (nil, false) }
            var pages: [String] = []
            var remaining = 95_996
            let pageCount = min(document.pageCount, 60)
            var incomplete = pageCount < document.pageCount
            for index in 0..<pageCount {
                let text = document.page(at: index)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if text.isEmpty { incomplete = true; continue }
                let bounded = String(decoding: text.utf8.prefix(remaining), as: UTF8.self)
                pages.append(bounded)
                remaining -= min(remaining, bounded.utf8.count + 2)
                if remaining == 0 {
                    incomplete = incomplete || bounded != text || index < pageCount - 1
                    break
                }
            }
            return (pages.isEmpty ? nil : pages.joined(separator: "\n\n"), incomplete)
        }
        if let text = plainText(file) { return (text, false) }
        if let image = CGImageSourceCreateWithData(file.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 3_200
            ]
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(image, 0, options as CFDictionary) else {
                return (nil, false)
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.automaticallyDetectsLanguage = true
            try? VNImageRequestHandler(cgImage: thumbnail).perform([request])
            let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            return (text.isEmpty ? nil : text, CGImageSourceGetCount(image) > 1)
        }
        return (nil, false)
    }

    nonisolated private static func plainText(_ file: File) -> String? {
        let text: String?
        if file.data.starts(with: [0xFF, 0xFE]) || file.data.starts(with: [0xFE, 0xFF]) {
            text = String(data: file.data, encoding: .utf16)
        } else {
            text = String(data: file.data, encoding: .utf8)
        }
        // Detect plain text from contents, including source formats the system has never registered.
        guard let text, !text.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0) && $0.value != 0xFEFF
        }) else { return nil }
        return text
    }
}
