import Foundation
import SwiftUI
import UIKit

enum CaptureMode: String, Codable, CaseIterable, Identifiable {
    case object, car

    var id: String { rawValue }
    var title: String { self == .object ? "Object" : "Car" }
    var symbol: String { self == .object ? "cube.transparent" : "car.side" }
    var blurb: String {
        self == .object
            ? "Shoes, parts, helmets, anything you can walk around."
            : "Three guided laps around the whole car. Best on a cloudy day."
    }
}

struct Scan: Codable, Identifiable, Hashable {
    enum Status: String, Codable { case captured, building, ready, failed }

    var id = UUID()
    var name: String
    var created = Date()
    var mode: CaptureMode
    var status: Status = .captured
    var failure: String?
    var photoCount = 0
    var edits = ScanEdits()
    var isSample = false

    static func == (a: Scan, b: Scan) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Scans live in Documents/Scans/<id>/ with scan.json, Images/, Checkpoint/, model.usdz and thumbnail.jpg.
@MainActor
final class ScanStore: ObservableObject {
    @Published private(set) var scans: [Scan] = []
    @Published private(set) var thumbnailVersion = 0

    static let sampleID = UUID(uuidString: "00000000-0000-0000-0000-00000000C0DE")!

    let root: URL

    init(root: URL? = nil) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.root = root ?? docs.appendingPathComponent("Scans", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        reload()
    }

    func reload() {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var loaded: [Scan] = folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("scan.json")) else { return nil }
            return try? JSONDecoder().decode(Scan.self, from: data)
        }
        if !loaded.contains(where: { $0.id == Self.sampleID }) {
            let sample = Scan(id: Self.sampleID, name: "Sample coupe", created: .distantPast, mode: .car,
                              status: .ready, isSample: true)
            save(sample)
            loaded.append(sample)
        }
        // Builds interrupted by the app closing can be started again.
        for i in loaded.indices where loaded[i].status == .building {
            loaded[i].status = .captured
        }
        scans = loaded.sorted { $0.created > $1.created }
    }

    func folder(for scan: Scan) -> URL { root.appendingPathComponent(scan.id.uuidString, isDirectory: true) }
    func imagesFolder(for scan: Scan) -> URL { folder(for: scan).appendingPathComponent("Images", isDirectory: true) }
    func checkpointFolder(for scan: Scan) -> URL { folder(for: scan).appendingPathComponent("Checkpoint", isDirectory: true) }
    func modelURL(for scan: Scan) -> URL { folder(for: scan).appendingPathComponent("model.usdz") }
    func thumbnailURL(for scan: Scan) -> URL { folder(for: scan).appendingPathComponent("thumbnail.jpg") }
    /// The quick model built straight from the LiDAR mesh, kept as a fallback for the photo build.
    func lidarModelURL(for scan: Scan) -> URL { folder(for: scan).appendingPathComponent("lidar.usdz") }
    /// Scans from Crispy's LiDAR scanner carry their camera poses; Apple capture scans don't.
    func isLidarCapture(_ scan: Scan) -> Bool {
        FileManager.default.fileExists(atPath: imagesFolder(for: scan).appendingPathComponent("keyframes.json").path)
    }
    /// Geometry after sculpting and cleanup, in the grounded scan's frame.
    func editedMeshURL(for scan: Scan) -> URL { folder(for: scan).appendingPathComponent("edited.mesh") }

    func newScan(mode: CaptureMode) -> Scan {
        let count = scans.filter { $0.mode == mode && !$0.isSample }.count + 1
        let scan = Scan(name: mode == .car ? "Car \(count)" : "Scan \(count)", mode: mode)
        try? FileManager.default.createDirectory(at: imagesFolder(for: scan), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: checkpointFolder(for: scan), withIntermediateDirectories: true)
        return scan
    }

    func save(_ scan: Scan) {
        let folder = folder(for: scan)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(scan) {
            try? data.write(to: folder.appendingPathComponent("scan.json"), options: .atomic)
        }
        if let index = scans.firstIndex(where: { $0.id == scan.id }) {
            scans[index] = scan
        } else {
            scans.insert(scan, at: 0)
        }
    }

    func delete(_ scan: Scan) {
        try? FileManager.default.removeItem(at: folder(for: scan))
        scans.removeAll { $0.id == scan.id }
    }

    /// Removes a capture that was cancelled before any photo was kept.
    func discard(_ scan: Scan) {
        guard !scans.contains(where: { $0.id == scan.id }) else { return }
        try? FileManager.default.removeItem(at: folder(for: scan))
    }

    func saveThumbnail(_ image: UIImage, for scan: Scan) {
        guard let data = image.jpegData(compressionQuality: 0.85) else { return }
        try? data.write(to: thumbnailURL(for: scan), options: .atomic)
        thumbnailVersion += 1
    }

    func thumbnail(for scan: Scan) -> UIImage? {
        UIImage(contentsOfFile: thumbnailURL(for: scan).path)
    }

    /// The scan's model before style edits, grounded and centered, with any geometry edits applied.
    func baseModel(for scan: Scan) throws -> CrispyModel {
        try Self.loadBase(isSample: scan.isSample, modelURL: modelURL(for: scan),
                          editedURL: scan.edits.geometryRevision > 0 ? editedMeshURL(for: scan) : nil)
    }

    nonisolated static func loadBase(isSample: Bool, modelURL: URL, editedURL: URL?) throws -> CrispyModel {
        let original = isSample ? SampleModels.coupe() : MeshOps.grounded(try MeshImporter.load(usdz: modelURL))
        if let editedURL, let data = try? Data(contentsOf: editedURL),
           let edited = try? MeshFile.model(from: data, original: original) {
            return edited
        }
        return original
    }

    nonisolated static func saveEdited(_ model: CrispyModel?, to url: URL) {
        guard let model else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? MeshFile.data(for: model).write(to: url, options: .atomic)
    }
}
