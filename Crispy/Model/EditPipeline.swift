import CoreGraphics
import Foundation
import simd

/// Turns a scan plus its edits into the model that is shown and exported.
enum EditPipeline {
    struct Shaped {
        var frame: EditFrame
        var parts: [MeshPart]
    }

    /// Rotation, crop, grounding and scale. Safe to run off the main thread.
    static func shaped(_ base: CrispyModel, edits: ScanEdits, fixedOffset: SIMD3<Float>? = nil) -> Shaped {
        let result = MeshOps.frame(for: base, rotation: edits.rotation, stretch: edits.stretch, crop: edits.crop,
                                   scale: edits.scale, fixedOffset: fixedOffset)
        return Shaped(frame: result.frame, parts: result.parts)
    }

    /// Paint and finish. Safe to run off the main thread.
    static func styled(_ parts: [MeshPart], edits: ScanEdits) -> [MeshPart] {
        parts.map { TextureBaker.styled($0, paint: edits.paint, finish: edits.finish) }
    }

    @MainActor
    static func labels(_ edits: ScanEdits, frame: EditFrame) -> [MeshPart] {
        edits.labels.compactMap { LabelGeometry.placed($0, frame: frame) }
    }

    @MainActor
    static func model(_ base: CrispyModel, edits: ScanEdits) -> CrispyModel {
        let shaped = shaped(base, edits: edits)
        return CrispyModel(parts: styled(shaped.parts, edits: edits) + labels(edits, frame: shaped.frame))
    }
}

enum ExportFormat: String, CaseIterable, Identifiable {
    case usdz, glb, stl, redline

    var id: String { rawValue }

    var title: String {
        switch self {
        case .usdz: "USDZ"
        case .glb: "GLB"
        case .stl: "STL"
        case .redline: "Redline ready"
        }
    }

    var detail: String {
        switch self {
        case .usdz: "Opens in AR on any iPhone or iPad"
        case .glb: "For the web, Blender and games"
        case .stl: "For 3D printing, in millimeters"
        case .redline: "Light model for the map, nose forward"
        }
    }

    var symbol: String {
        switch self {
        case .usdz: "arkit"
        case .glb: "cube"
        case .stl: "printer"
        case .redline: "car.side"
        }
    }

    var fileExtension: String {
        switch self {
        case .usdz: "usdz"
        case .glb, .redline: "glb"
        case .stl: "stl"
        }
    }
}

enum Exporter {
    /// Triangle budget for the Redline map car.
    static let redlineTriangles = 12_000

    static func data(_ model: CrispyModel, format: ExportFormat) throws -> Data {
        switch format {
        case .usdz: return USDZWriter.data(for: model)
        case .glb: return try GLBWriter.data(for: model)
        case .stl: return STLWriter.data(for: model)
        case .redline: return try GLBWriter.data(for: redlineModel(model))
        }
    }

    /// A small vertex colored model, grounded, centered and facing +Z, for use as a map puck.
    static func redlineModel(_ model: CrispyModel) -> CrispyModel {
        let grounded = MeshOps.grounded(model)
        return CrispyModel(parts: [MeshOps.lowPoly(grounded, targetTriangles: redlineTriangles)])
    }

    static func write(_ model: CrispyModel, format: ExportFormat, name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = name.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
        let suffix = format == .redline ? " Redline" : ""
        let url = folder.appendingPathComponent("\(safe.isEmpty ? "Scan" : safe)\(suffix).\(format.fileExtension)")
        try data(model, format: format).write(to: url, options: .atomic)
        return url
    }
}
