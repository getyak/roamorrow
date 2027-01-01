import Foundation
import Photos

enum FootprintFilmPhotoError: Error, Sendable {
    case denied
    case failed
}

enum FootprintFilmPhotos {
    /// Requests only add-only access at the moment the traveler chooses Save to Photos.
    static func saveVideo(at url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw FootprintFilmPhotoError.denied
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
        } catch {
            throw FootprintFilmPhotoError.failed
        }
    }
}
