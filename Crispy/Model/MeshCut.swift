import Foundation
import simd

extension MeshTools {
    /// Cuts the model with a plane and keeps the side the normal points to. Triangles that cross the plane are
    /// split, so the edge is clean, and with `cap` the opening is closed with a flat face.
    static func slice(_ model: CrispyModel, point: SIMD3<Float>, normal: SIMD3<Float>, cap: Bool) -> CrispyModel {
        let n = simd_normalize(normal)
        var out = model
        for pi in model.parts.indices {
            out.parts[pi] = slice(model.parts[pi], point: point, normal: n)
        }
        if cap {
            out = capPlane(out, point: point, normal: n)
        }
        refreshNormals(&out)
        return out
    }

    private static func slice(_ src: MeshPart, point: SIMD3<Float>, normal n: SIMD3<Float>) -> MeshPart {
        let d = src.positions.map { simd_dot($0 - point, n) }
        guard d.contains(where: { $0 < 0 }) else { return src }
        var part = src
        part.indices = []
        var cuts: [UInt64: UInt32] = [:]
        func cut(_ a: UInt32, _ b: UInt32) -> UInt32 {
            if d[Int(a)] == 0 { return a }
            let key = UInt64(min(a, b)) << 32 | UInt64(max(a, b))
            if let existing = cuts[key] { return existing }
            let t = d[Int(a)] / (d[Int(a)] - d[Int(b)])
            let id = UInt32(part.positions.count)
            part.positions.append(simd_mix(src.positions[Int(a)], src.positions[Int(b)], SIMD3(repeating: t)))
            if src.hasNormals { part.normals.append(simd_mix(src.normals[Int(a)], src.normals[Int(b)], SIMD3(repeating: t))) }
            if src.hasUVs { part.uvs.append(simd_mix(src.uvs[Int(a)], src.uvs[Int(b)], SIMD2(repeating: t))) }
            if src.hasColors { part.colors.append(simd_mix(src.colors[Int(a)], src.colors[Int(b)], SIMD4(repeating: t))) }
            cuts[key] = id
            return id
        }
        var i = 0
        while i + 2 < src.indices.count {
            let tri = [src.indices[i], src.indices[i + 1], src.indices[i + 2]]
            i += 3
            let inside = tri.map { d[Int($0)] >= 0 }
            let count = inside.filter { $0 }.count
            if count == 3 { part.indices += tri; continue }
            if count == 0 { continue }
            var polygon: [UInt32] = []
            for k in 0..<3 {
                let a = tri[k], b = tri[(k + 1) % 3]
                if inside[k] { polygon.append(a) }
                if inside[k] != inside[(k + 1) % 3] {
                    let c = inside[k] ? cut(a, b) : cut(b, a)
                    if polygon.last != c { polygon.append(c) }
                }
            }
            if polygon.count >= 3, polygon.first == polygon.last { polygon.removeLast() }
            guard polygon.count >= 3 else { continue }
            for k in 1..<(polygon.count - 1) {
                let t = [polygon[0], polygon[k], polygon[k + 1]]
                if Set(t).count == 3 { part.indices += t }
            }
        }
        return MeshOps.compacted(part, indices: part.indices)
    }

    /// Closes openings that lie flat on a plane with a face that looks away from the kept side.
    static func capPlane(_ model: CrispyModel, point: SIMD3<Float>, normal n: SIMD3<Float>) -> CrispyModel {
        let mesh = WeldedMesh(model)
        let eps = max(simd_reduce_max(model.bounds.size), 1e-3) * 1e-4
        let loops = mesh.boundaryLoops().filter { loop in
            loop.allSatisfy { abs(simd_dot(mesh.positions[Int($0.from)] - point, n)) < eps }
        }
        guard !loops.isEmpty else { return model }
        let helper: SIMD3<Float> = abs(n.y) < 0.9 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
        let u = simd_normalize(simd_cross(helper, n))
        let v = simd_cross(n, u)
        var out = model
        for loop in loops {
            let pi = Int(mesh.trianglePart[Int(loop[0].triangle)])
            var part = out.parts[pi]
            var locals: [UInt32] = []
            var flat: [SIMD2<Float>] = []
            for step in loop {
                let p = mesh.positions[Int(step.from)]
                // Caps get their own vertices so the flat face shades crisply.
                locals.append(UInt32(part.positions.count))
                part.positions.append(p)
                if !part.normals.isEmpty { part.normals.append(-n) }
                if !part.uvs.isEmpty { part.uvs.append(SIMD2(0.5, 0.5)) }
                if !part.colors.isEmpty { part.colors.append(SIMD4(1, 1, 1, 1)) }
                flat.append(SIMD2(simd_dot(p, u), simd_dot(p, v)))
            }
            for tri in earClip(flat) {
                // Counter-clockwise in (u, v) faces +n; caps face -n.
                part.indices += [locals[tri.0], locals[tri.2], locals[tri.1]]
            }
            out.parts[pi] = part
        }
        return out
    }

    /// Triangulates a simple polygon. Returns index triples, counter-clockwise.
    static func earClip(_ points: [SIMD2<Float>]) -> [(Int, Int, Int)] {
        let count = points.count
        guard count >= 3 else { return [] }
        var area: Float = 0
        for i in 0..<count {
            let a = points[i], b = points[(i + 1) % count]
            area += a.x * b.y - b.x * a.y
        }
        var order = Array(0..<count)
        if area < 0 { order.reverse() }
        func cross(_ o: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        func inTriangle(_ p: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>) -> Bool {
            if p == a || p == b || p == c { return false }
            // Points on an edge count as inside, so a reflex corner touching the ear blocks it.
            return cross(a, b, p) >= 0 && cross(b, c, p) >= 0 && cross(c, a, p) >= 0
        }
        var result: [(Int, Int, Int)] = []
        if count > 4000 {
            // Too big to clip quickly: a fan from the first point.
            for k in 1..<(order.count - 1) { result.append((order[0], order[k], order[k + 1])) }
            return result
        }
        var guardCount = 0
        var i = 0
        while order.count > 3 && guardCount < count * count {
            guardCount += 1
            let n = order.count
            let idx = i % n
            let ia = order[(idx + n - 1) % n], ib = order[idx], ic = order[(idx + 1) % n]
            let a = points[ia], b = points[ib], c = points[ic]
            var isEar = cross(a, b, c) > 0
            if isEar {
                for k in order where k != ia && k != ib && k != ic {
                    if inTriangle(points[k], a, b, c) { isEar = false; break }
                }
            }
            if isEar || guardCount > n * 2 {
                // An ear, or nothing clips cleanly (collinear points): take this corner.
                result.append((ia, ib, ic))
                order.remove(at: idx)
                i = max(0, idx - 1)
                guardCount = 0
            } else {
                i = (idx + 1) % n
            }
        }
        if order.count == 3 { result.append((order[0], order[1], order[2])) }
        return result
    }
}
