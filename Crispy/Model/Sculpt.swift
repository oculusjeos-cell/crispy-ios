import Foundation
import simd

enum SculptBrush: String, CaseIterable, Identifiable, Codable {
    case draw, smooth, inflate, flatten, pinch, grab

    var id: String { rawValue }
    var title: String {
        switch self {
        case .draw: "Draw"
        case .smooth: "Smooth"
        case .inflate: "Inflate"
        case .flatten: "Flatten"
        case .pinch: "Pinch"
        case .grab: "Grab"
        }
    }

    var symbol: String {
        switch self {
        case .draw: "scribble"
        case .smooth: "drop"
        case .inflate: "circle.dotted.and.circle"
        case .flatten: "rectangle.compress.vertical"
        case .pinch: "arrow.down.right.and.arrow.up.left"
        case .grab: "hand.draw"
        }
    }

    /// Brushes whose push can be reversed (dig in instead of build up).
    var canInvert: Bool { self == .draw || self == .inflate || self == .pinch }
}

/// Deforms a model's surface in the scan's own frame. Works on welded vertices so seams never open.
final class SculptEngine {
    private(set) var mesh: WeldedMesh
    private var normals: [SIMD3<Float>]
    private struct GrabItem {
        var vertex: Int32
        var weight: Float
        var origin: SIMD3<Float>
    }

    private var grabSets: [[GrabItem]] = []
    /// Welded vertices moved since the last `takeTouched()`.
    private var touched = Set<Int32>()
    private var triangleCentroidsDirty = true
    private var centroids: [SIMD3<Float>] = []

    init(model: CrispyModel) {
        mesh = WeldedMesh(model)
        normals = mesh.normals()
    }

    var hasTouched: Bool { !touched.isEmpty }

    func takeTouched() -> [Int32] {
        defer { touched.removeAll(keepingCapacity: true) }
        return Array(touched)
    }

    func refreshNormals() { normals = mesh.normals() }

    func currentNormals() -> [SIMD3<Float>] { normals }

    @inline(__always) private static func falloff(_ d2: Float, _ r2: Float) -> Float {
        let t = 1 - d2 / r2
        return t * t
    }

    private func inside(_ center: SIMD3<Float>, _ radius: Float) -> [(Int32, Float)] {
        let r2 = radius * radius
        var out: [(Int32, Float)] = []
        for (i, p) in mesh.positions.enumerated() {
            let d2 = simd_distance_squared(p, center)
            if d2 < r2 { out.append((Int32(i), Self.falloff(d2, r2))) }
        }
        return out
    }

    /// One touch of the brush. `strength` is 0...1; `radius` is in the scan's units.
    func dab(center: SIMD3<Float>, radius: Float, brush: SculptBrush, strength: Float, invert: Bool) {
        guard radius > 0, brush != .grab else { return }
        let hits = inside(center, radius)
        guard !hits.isEmpty else { return }
        let sign: Float = invert ? -1 : 1
        let s = max(0, min(strength, 1))
        var areaNormal = SIMD3<Float>.zero
        var areaCenter = SIMD3<Float>.zero
        var weightSum: Float = 0
        for (v, w) in hits {
            areaNormal += normals[Int(v)] * w
            areaCenter += mesh.positions[Int(v)] * w
            weightSum += w
        }
        let n = simd_length(areaNormal) > 1e-9 ? simd_normalize(areaNormal) : SIMD3<Float>(0, 1, 0)
        let c = areaCenter / max(weightSum, 1e-9)
        let step = radius * 0.06 * s
        switch brush {
        case .draw:
            for (v, w) in hits { mesh.positions[Int(v)] += n * (step * w * sign) }
        case .inflate:
            for (v, w) in hits { mesh.positions[Int(v)] += normals[Int(v)] * (step * w * sign) }
        case .smooth:
            let snapshot = mesh.positions
            let amount = 0.65 * s
            for (v, w) in hits {
                let range = mesh.neighborRange(Int(v))
                guard !range.isEmpty else { continue }
                var avg = SIMD3<Float>.zero
                for k in range { avg += snapshot[Int(mesh.neighbors[k])] }
                avg /= Float(range.count)
                mesh.positions[Int(v)] = simd_mix(snapshot[Int(v)], avg, SIMD3(repeating: amount * w))
            }
        case .flatten:
            for (v, w) in hits {
                let p = mesh.positions[Int(v)]
                mesh.positions[Int(v)] = p - n * (simd_dot(p - c, n) * 0.5 * s * w)
            }
        case .pinch:
            for (v, w) in hits {
                let p = mesh.positions[Int(v)]
                var toward = center - p
                toward -= n * simd_dot(toward, n)
                mesh.positions[Int(v)] = p + toward * (0.12 * s * w * sign)
            }
        case .grab:
            break
        }
        for (v, _) in hits { touched.insert(v) }
        triangleCentroidsDirty = true
    }

    /// Starts a grab at one or more points (more than one when mirrored).
    func beginGrab(centers: [SIMD3<Float>], radius: Float) {
        var sets: [[GrabItem]] = []
        for center in centers {
            sets.append(inside(center, radius).map { GrabItem(vertex: $0.0, weight: $0.1, origin: mesh.positions[Int($0.0)]) })
        }
        grabSets = sets
    }

    /// Moves the grabbed area by a total movement since the grab started, one per center.
    func moveGrab(deltas: [SIMD3<Float>]) {
        for (set, delta) in zip(grabSets, deltas) {
            for item in set {
                mesh.positions[Int(item.vertex)] = item.origin + delta * item.weight
                touched.insert(item.vertex)
            }
        }
        triangleCentroidsDirty = true
    }

    func endGrab() { grabSets = [] }

    private var transformSet: [Int32] = []
    private var transformOrigins: [SIMD3<Float>] = []

    /// Starts moving the vertices of some triangles together. Returns their center.
    @discardableResult
    func beginTransform(triangles: Set<Int>) -> SIMD3<Float> {
        var seen = Set<Int32>()
        for t in triangles where t < mesh.triangles.count {
            let tri = mesh.triangles[t]
            seen.insert(tri.x); seen.insert(tri.y); seen.insert(tri.z)
        }
        transformSet = Array(seen)
        transformOrigins = transformSet.map { mesh.positions[Int($0)] }
        guard !transformOrigins.isEmpty else { return .zero }
        var b = Bounds.empty
        for p in transformOrigins { b.include(p) }
        return b.center
    }

    /// Places every moving vertex at `place(origin)`.
    func applyTransform(_ place: (SIMD3<Float>) -> SIMD3<Float>) {
        for (v, origin) in zip(transformSet, transformOrigins) {
            mesh.positions[Int(v)] = place(origin)
            touched.insert(v)
        }
        triangleCentroidsDirty = true
    }

    func endTransform() {
        transformSet = []
        transformOrigins = []
    }

    /// Global triangle numbers whose center lies within `radius` of `center`.
    func triangles(near center: SIMD3<Float>, radius: Float) -> [Int] {
        if triangleCentroidsDirty {
            centroids = mesh.triangles.map { t in
                (mesh.positions[Int(t.x)] + mesh.positions[Int(t.y)] + mesh.positions[Int(t.z)]) / 3
            }
            triangleCentroidsDirty = false
        }
        let r2 = radius * radius
        var out: [Int] = []
        for (i, c) in centroids.enumerated() where simd_distance_squared(c, center) < r2 { out.append(i) }
        return out
    }
}
