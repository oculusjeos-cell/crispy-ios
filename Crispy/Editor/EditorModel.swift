import Metal
import SceneKit
import SwiftUI
import UIKit

enum EditorTool: String, CaseIterable, Identifiable {
    case paint, finish, size, cut, text, sticker, turn

    var id: String { rawValue }
    var title: String {
        switch self {
        case .paint: "Paint"
        case .finish: "Finish"
        case .size: "Size"
        case .cut: "Cut"
        case .text: "Text"
        case .sticker: "Sticker"
        case .turn: "Turn"
        }
    }

    var symbol: String {
        switch self {
        case .paint: "paintbrush.pointed"
        case .finish: "sparkles"
        case .size: "ruler"
        case .cut: "scissors"
        case .text: "textformat"
        case .sticker: "face.smiling"
        case .turn: "rotate.3d"
        }
    }
}

@MainActor
final class EditorModel: ObservableObject {
    @Published private(set) var scan: Scan
    @Published var edits: ScanEdits { didSet { if edits != oldValue { scheduleRebuild(); scheduleSave() } } }
    @Published private(set) var display: CrispyModel?
    @Published private(set) var frame = EditFrame.identity
    @Published private(set) var loadError: String?
    @Published private(set) var isWorking = false

    let store: ScanStore
    private var base: CrispyModel?
    private var rebuildTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var styleCache: (key: String, shapeKey: String, parts: [MeshPart])?

    init(scan: Scan, store: ScanStore) {
        self.scan = scan
        self.store = store
        self.edits = scan.edits
    }

    func load() {
        guard base == nil else { return }
        let scan = self.scan, store = self.store
        isWorking = true
        Task {
            do {
                let model = try await Task.detached(priority: .userInitiated) { () -> CrispyModel in
                    if scan.isSample { return SampleModels.coupe() }
                    return MeshOps.grounded(try MeshImporter.load(usdz: store.modelURL(for: scan)))
                }.value
                base = model
                rebuild(immediately: true)
            } catch {
                loadError = error.localizedDescription
                isWorking = false
            }
        }
    }

    var dimensions: SIMD3<Float> { display.map { CrispyModel(parts: $0.parts.filter { $0.name != "text" && $0.name != "sticker" }).bounds.size } ?? .zero }

    /// Real size of the unscaled scan, in meters.
    var realDimensions: SIMD3<Float> { dimensions / max(edits.scale, 1e-6) }

    private func scheduleRebuild() { rebuild(immediately: false) }

    private func rebuild(immediately: Bool) {
        guard let base else { return }
        rebuildTask?.cancel()
        let edits = self.edits
        let shapeKey = "\(edits.yawDegrees)|\(edits.crop.lower)|\(edits.crop.upper)|\(edits.scale)"
        let styleKey = "\(edits.paint?.hex ?? "-")|\(edits.paint?.detail ?? 0)|\(edits.finish.rawValue)"
        let cached = styleCache
        isWorking = true
        rebuildTask = Task {
            if !immediately { try? await Task.sleep(for: .milliseconds(90)) }
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) { () -> (EditFrame, [MeshPart]) in
                let shaped = EditPipeline.shaped(base, edits: edits)
                if let cached, cached.key == styleKey, cached.shapeKey == shapeKey {
                    return (shaped.frame, cached.parts)
                }
                // Texture work is shared by every part of a scan; bake each distinct texture once.
                return (shaped.frame, EditPipeline.styled(shaped.parts, edits: edits))
            }.value
            guard !Task.isCancelled else { return }
            styleCache = (styleKey, shapeKey, result.1)
            frame = result.0
            display = CrispyModel(parts: result.1 + EditPipeline.labels(edits, frame: result.0))
            isWorking = false
        }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            scan.edits = edits
            store.save(scan)
        }
    }

    func rename(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        scan.name = trimmed
        store.save(scan)
    }

    /// Adds a label at a point tapped on the shown model.
    func placeLabel(kind: LabelItem.Kind, text: String, hex: String, size: Float,
                    at point: SIMD3<Float>, normal: SIMD3<Float>) {
        let basePoint = frame.invert(point)
        let baseNormal = frame.rotation.inverse.act(normal)
        edits.labels.append(LabelItem(kind: kind, text: text, hex: hex, position: basePoint, normal: baseNormal, size: size))
    }

    func finishEditing() {
        saveTask?.cancel()
        scan.edits = edits
        store.save(scan)
        if let display { store.saveThumbnail(Self.snapshot(display), for: scan) }
    }

    func export(_ format: ExportFormat) async throws -> URL {
        guard let display else { throw MeshImportError.empty }
        let name = scan.name
        return try await Task.detached(priority: .userInitiated) {
            try Exporter.write(display, format: format, name: name)
        }.value
    }

    static func snapshot(_ model: CrispyModel, size: CGSize = CGSize(width: 600, height: 600)) -> UIImage {
        let scene = SceneBuilder.stage()
        scene.background.contents = UIColor(red: 0.09, green: 0.09, blue: 0.1, alpha: 1)
        scene.rootNode.addChildNode(SceneBuilder.node(for: model))
        let camera = SceneBuilder.camera(for: model.bounds)
        scene.rootNode.addChildNode(camera)
        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        return renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
    }
}

enum LengthFormat {
    static var usesFeet: Bool { Locale.current.measurementSystem == .us }

    static func string(_ meters: Float) -> String {
        if usesFeet {
            let inches = Double(meters) / 0.0254
            if inches >= 36 {
                let feet = Int(inches / 12)
                let rest = Int((inches - Double(feet) * 12).rounded())
                return rest == 12 ? "\(feet + 1) ft" : "\(feet) ft \(rest) in"
            }
            return inches >= 10 ? "\(Int(inches.rounded())) in" : String(format: "%.1f in", inches)
        }
        if meters >= 1 { return String(format: "%.2f m", meters) }
        if meters >= 0.1 { return "\(Int((meters * 100).rounded())) cm" }
        return String(format: "%.1f cm", meters * 100)
    }
}
