import CoreMotion
import Foundation
import Photos
import SwiftUI

enum PhotoSaver {
    /// Saves a developed photo, with the original RAW attached when given.
    static func save(_ photo: Data, raw: Data?, completion: @escaping (String?) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                completion("Allow Crispy to add photos in Settings to save your shots.")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: photo, options: nil)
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
