import CoreGraphics
import Foundation
import RealityKit
import simd
import UIKit

/// Builds text and sticker meshes and places them on the model.
@MainActor
enum LabelGeometry {
    private static var cache: [String: MeshPart] = [:]

    /// A mesh 1 unit tall, centered on the origin and facing +Z.
    static func localPart(for item: LabelItem) -> MeshPart? {
        let key = "\(item.kind.rawValue)|\(item.text)|\(item.hex)"
        if let cached = cache[key] { return cached }
        let part: MeshPart?
        switch item.kind {
        case .text: part = textPart(item.text, hex: item.hex)
        case .sticker: part = stickerPart(item.text)
        }
        if let part { cache[key] = part }
        return part
    }

    static func textPart(_ text: String, hex: String) -> MeshPart? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let font = UIFont.systemFont(ofSize: 1, weight: .heavy)
        let mesh = MeshResource.generateText(trimmed, extrusionDepth: 0.12, font: font)
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        for model in mesh.contents.models {
            for meshPart in model.parts {
                let base = UInt32(positions.count)
                let p = meshPart.positions.elements
                positions += p
                if let n = meshPart.normals?.elements, n.count == p.count {
                    normals += n
                } else {
                    normals += Array(repeating: SIMD3(0, 0, 1), count: p.count)
                }
                indices += (meshPart.triangleIndices?.elements ?? []).map { $0 + base }
            }
        }
        guard !positions.isEmpty, !indices.isEmpty else { return nil }
        var part = MeshPart(name: "text", positions: positions, normals: normals, indices: indices)
        let b = CrispyModel(parts: [part]).bounds
        let height = max(b.size.y, 1e-4)
        part.positions = part.positions.map { SIMD3(($0.x - b.center.x) / height, ($0.y - b.center.y) / height,
                                                    ($0.z - b.max.z) / height) }
        part.material = SurfaceMaterial(baseColor: ColorHex.linear(hex), metallic: 0, roughness: 0.4)
        return part
    }

    static func stickerPart(_ emoji: String) -> MeshPart? {
        guard let image = renderEmoji(emoji) else { return nil }
        let h: Float = 0.5
        var part = MeshPart(name: "sticker",
                            positions: [SIMD3(-h, -h, 0), SIMD3(h, -h, 0), SIMD3(h, h, 0), SIMD3(-h, h, 0)],
                            normals: Array(repeating: SIMD3(0, 0, 1), count: 4),
                            uvs: [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)],
                            indices: [0, 1, 2, 0, 2, 3])
        part.texture = image
        part.material = SurfaceMaterial(baseColor: SIMD4(1, 1, 1, 1), metallic: 0, roughness: 0.5,
                                        doubleSided: false, usesAlpha: true)
        return part
    }

    static func renderEmoji(_ emoji: String, size: CGFloat = 256) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)
        let image = renderer.image { _ in
            let text = emoji as NSString
            let font = UIFont.systemFont(ofSize: size * 0.82)
            let attributes: [NSAttributedString.Key: Any] = [.font: font]
            let measured = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: (size - measured.width) / 2, y: (size - measured.height) / 2), withAttributes: attributes)
        }
        return image.cgImage
    }

    /// The label mesh in the edited model's frame.
    static func placed(_ item: LabelItem, frame: EditFrame) -> MeshPart? {
        guard let local = localPart(for: item) else { return nil }
        let position = frame.apply(item.position)
        let z = simd_normalize(frame.applyNormal(item.normal))
        let up: SIMD3<Float> = abs(z.y) > 0.92 ? SIMD3(0, 0, -1) : SIMD3(0, 1, 0)
        let x = simd_normalize(simd_cross(up, z))
        let y = simd_cross(z, x)
        let s = item.size * frame.scale
        let lift: Float = 0.0015 * max(frame.scale, 0.05)
        var out = local
        out.name = item.kind == .text ? "text" : "sticker"
        out.positions = local.positions.map { v in position + x * (v.x * s) + y * (v.y * s) + z * (v.z * s + lift) }
        out.normals = local.normals.map { n in simd_normalize(x * n.x + y * n.y + z * n.z) }
        return out
    }
}
