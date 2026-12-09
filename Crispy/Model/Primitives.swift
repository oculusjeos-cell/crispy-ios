import Foundation
import simd

/// Basic shapes to add to a model. Each is about 1 unit across, centered on the origin, sitting on y = 0, with
/// enough triangles to sculpt.
enum Primitive: String, CaseIterable, Identifiable {
    case cube, sphere, cylinder, cone, torus, plane

    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .cube: "cube"
        case .sphere: "circle"
        case .cylinder: "cylinder"
        case .cone: "cone"
        case .torus: "circle.circle"
        case .plane: "square"
        }
    }

    func part() -> MeshPart {
        var part: MeshPart
        switch self {
        case .cube: part = Self.cube(segments: 8)
        case .sphere: part = Self.lathe(profile: (0...24).map { i in
                let a = Float.pi * Float(i) / 24
                return SIMD2(sin(a) * 0.5, 0.5 - cos(a) * 0.5)
            }, sides: 40)
        case .cylinder: part = Self.lathe(profile: [SIMD2(0, 0)] + (0...8).map { SIMD2(0.5, Float($0) / 8) } + [SIMD2(0, 1)],
                                          sides: 40)
        case .cone: part = Self.lathe(profile: [SIMD2(0, 0)] + (0...10).map { SIMD2(0.5 * (1 - Float($0) / 10), Float($0) / 10) },
                                      sides: 40)
        case .torus: part = Self.lathe(profile: (0...24).map { i in
                let a = 2 * Float.pi * Float(i) / 24
                return SIMD2(0.35 + 0.15 * cos(a), 0.15 + 0.15 * sin(a))
            }, sides: 48)
        case .plane: part = Self.grid(segments: 16)
        }
        part.name = "shape"
        part.material = SurfaceMaterial(baseColor: SIMD4(0.72, 0.72, 0.74, 1), metallic: 0, roughness: 0.5,
                                        doubleSided: self == .plane)
        part.recomputeNormals()
        return part
    }

    /// Spins a profile (radius, height) around y. The profile runs bottom to top.
    static func lathe(profile: [SIMD2<Float>], sides: Int) -> MeshPart {
        var part = MeshPart(name: "shape", positions: [], indices: [])
        let rows = profile.count
        for (r, point) in profile.enumerated() {
            for s in 0...sides {
                let a = 2 * Float.pi * Float(s) / Float(sides)
                part.positions.append(SIMD3(point.x * cos(a), point.y, -point.x * sin(a)))
                part.uvs.append(SIMD2(Float(s) / Float(sides), Float(r) / Float(max(rows - 1, 1))))
            }
        }
        let stride = UInt32(sides + 1)
        for r in 0..<(rows - 1) {
            for s in 0..<sides {
                let a = UInt32(r) * stride + UInt32(s), b = a + 1, c = a + stride, d = c + 1
                part.indices += [a, b, d, a, d, c]
            }
        }
        return removingDegenerate(part)
    }

    static func cube(segments n: Int) -> MeshPart {
        var part = MeshPart(name: "shape", positions: [], indices: [])
        // Each face: origin corner, and two edge directions, chosen so faces wind counter-clockwise from outside.
        let faces: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
            (SIMD3(-0.5, 0, 0.5), SIMD3(1, 0, 0), SIMD3(0, 1, 0)),   // front
            (SIMD3(0.5, 0, -0.5), SIMD3(-1, 0, 0), SIMD3(0, 1, 0)),  // back
            (SIMD3(0.5, 0, 0.5), SIMD3(0, 0, -1), SIMD3(0, 1, 0)),   // right
            (SIMD3(-0.5, 0, -0.5), SIMD3(0, 0, 1), SIMD3(0, 1, 0)),  // left
            (SIMD3(-0.5, 1, 0.5), SIMD3(1, 0, 0), SIMD3(0, 0, -1)),  // top
            (SIMD3(-0.5, 0, -0.5), SIMD3(1, 0, 0), SIMD3(0, 0, 1)),  // bottom
        ]
        for (origin, u, v) in faces {
            let base = UInt32(part.positions.count)
            for j in 0...n {
                for i in 0...n {
                    part.positions.append(origin + u * (Float(i) / Float(n)) + v * (Float(j) / Float(n)))
                    part.uvs.append(SIMD2(Float(i) / Float(n), Float(j) / Float(n)))
                }
            }
            let row = UInt32(n + 1)
            for j in 0..<n {
                for i in 0..<n {
                    let a = base + UInt32(j) * row + UInt32(i), b = a + 1, c = a + row, d = c + 1
                    part.indices += [a, b, d, a, d, c]
                }
            }
        }
        return part
    }

    static func grid(segments n: Int) -> MeshPart {
        var part = MeshPart(name: "shape", positions: [], indices: [])
        for j in 0...n {
            for i in 0...n {
                part.positions.append(SIMD3(-0.5 + Float(i) / Float(n), 0, 0.5 - Float(j) / Float(n)))
                part.uvs.append(SIMD2(Float(i) / Float(n), Float(j) / Float(n)))
            }
        }
        let row = UInt32(n + 1)
        for j in 0..<n {
            for i in 0..<n {
                let a = UInt32(j) * row + UInt32(i), b = a + 1, c = a + row, d = c + 1
                part.indices += [a, b, d, a, d, c]
            }
        }
        return part
    }

    /// Drops zero area triangles (at the poles of spun shapes).
    static func removingDegenerate(_ part: MeshPart) -> MeshPart {
        var kept: [UInt32] = []
        var i = 0
        while i + 2 < part.indices.count {
            let a = part.positions[Int(part.indices[i])], b = part.positions[Int(part.indices[i + 1])]
            let c = part.positions[Int(part.indices[i + 2])]
            if simd_length(simd_cross(b - a, c - a)) > 1e-9 { kept += [part.indices[i], part.indices[i + 1], part.indices[i + 2]] }
            i += 3
        }
        return MeshOps.compacted(part, indices: kept)
    }
}
