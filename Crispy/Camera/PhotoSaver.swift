import CoreMotion
import Foundation
import Photos
import SwiftUI

enum PhotoSaver {
    /// Saves a photo (with `type` as its file type when it isn't HEIC or JPEG), with the original RAW attached when given.
    static func save(_ photo: Data, type: String?, raw: Data?, completion: @escaping (String?) -> Void) {
        withAccess { granted in
            guard granted else {
                completion("Allow Crispy to add photos in Settings to save your shots.")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                var photoOptions: PHAssetResourceCreationOptions?
                if let type {
                    photoOptions = PHAssetResourceCreationOptions()
                    photoOptions?.uniformTypeIdentifier = type
                }
                request.addResource(with: .photo, data: photo, options: photoOptions)
                if let raw {
                    let options = PHAssetResourceCreationOptions()
                    options.uniformTypeIdentifier = "com.adobe.raw-image"
                    request.addResource(with: .alternatePhoto, data: raw, options: options)
                }
            }) { ok, _ in
                completion(ok ? nil : "Couldn't save that photo.")
            }
        }
    }

    /// Goes straight to saving once access was granted; only asks the first time.
    private static func withAccess(_ body: @escaping (Bool) -> Void) {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .authorized || status == .limited { body(true); return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { body($0 == .authorized || $0 == .limited) }
    }

    /// Saves a recorded movie file.
    static func saveVideo(_ url: URL, completion: @escaping (String?) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                completion("Allow Crispy to add photos in Settings to save your videos.")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: options)
            }) { ok, _ in
                completion(ok ? nil : "Couldn't save that video.")
            }
        }
    }
}

/// Tilt of the phone around the lens axis, for the level line.
final class LevelMeter: ObservableObject {
    @Published private(set) var roll: Double = 0
    private let motion = CMMotionManager()

    func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let g = data?.gravity else { return }
            // 0 when the phone is upright in portrait.
            self?.roll = atan2(g.x, -g.y)
        }
    }

    func stop() { motion.stopDeviceMotionUpdates() }
}
