import CoreLocation
import Photos

enum PhotoSaver {
    struct AccessDenied: LocalizedError {
        var errorDescription: String? { "Photos access is off. Turn it on in Settings to save videos there." }
    }

    static func save(_ video: URL, location: CLLocation? = nil) async throws {
        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else { throw AccessDenied() }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .video, fileURL: video, options: nil)
            if let location { request.location = location }
        }
    }
}
