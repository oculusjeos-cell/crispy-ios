import CoreGraphics
import Foundation
import simd

/// Surface settings for one mesh part. Colors are linear RGB, 0...1.
struct SurfaceMaterial: Codable, Equatable {
    var baseColor: SIMD4<Float> = SIMD4(1, 1, 1, 1)
    var metallic: Float = 0
    var roughness: Float = 0.6
    var doubleSided: Bool = false
    /// Stickers use the texture's alpha.
    var usesAlpha: Bool = false
}

/// One triangle mesh with a single material. Texture coordinates use the USD convention: v = 0 is the bottom
/// of the image.
struct MeshPart {
    var name: String
    var positions: [SIMD3<Float>]
    var normals: [SIMD3<Float>] = []
    var uvs: [SIMD2<Float>] = []
    var colors: [SIMD4<Float>] = []
    var indices: [UInt32]
    var material = SurfaceMaterial()
    var texture: CGImage?

    var triangleCount: Int { indices.count / 3 }
    var hasNormals: Bool { normals.count == positions.count && !positions.isEmpty }
    var hasUVs: Bool { uvs.count == positions.count && !positions.isEmpty }
    var hasColors: Bool { colors.count == positions.count && !positions.isEmpty }
}

struct Bounds: Equatable {
    var min: SIMD3<Float>
    var max: SIMD3<Float>

    var size: SIMD3<Float> { max - min }
    var center: SIMD3<Float> { (min + max) / 2 }

    static let empty = Bounds(min: SIMD3(repeating: .greatestFiniteMagnitude),
                              max: SIMD3(repeating: -.greatestFiniteMagnitude))
    var isEmpty: Bool { min.x > max.x }

    mutating func include(_ p: SIMD3<Float>) {
        min = simd_min(min, p)
        max = simd_max(max, p)
    }
}

/// A whole model: one or more parts in meters, Y up.
struct CrispyModel {
    var parts: [MeshPart]

    var triangleCount: Int { parts.reduce(0) { $0 + $1.triangleCount } }
    var vertexCount: Int { parts.reduce(0) { $0 + $1.positions.count } }

    var bounds: Bounds {
        var b = Bounds.empty
        for part in parts { for p in part.positions { b.include(p) } }
        return b.isEmpty ? Bounds(min: .zero, max: .zero) : b
    }
}

extension MeshPart {
    /// Smooth vertex normals from face normals, weighted by triangle area.
    mutating func recomputeNormals() {
        var result = [SIMD3<Float>](repeating: .zero, count: positions.count)
        var i = 0
        while i + 2 < indices.count {
            let a = Int(indices[i]), b = Int(indices[i + 1]), c = Int(indices[i + 2])
            let n = simd_cross(positions[b] - positions[a], positions[c] - positions[a])
            result[a] += n; result[b] += n; result[c] += n
            i += 3
        }
        normals = result.map { simd_length($0) > 1e-12 ? simd_normalize($0) : SIMD3(0, 1, 0) }
    }
}
