import CoreGraphics
import Foundation
import simd

/// The box around the thing being scanned. `center` is the middle of the bottom face, on the ground.
/// `size` is width (x), height (y) and depth (z) in meters. `yaw` turns the box around +Y.
struct ScanBox: Codable, Equatable {
    var center: SIMD3<Float>
    var size: SIMD3<Float>
    var yaw: Float = 0

    var rotation: simd_quatf { simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0)) }
    var middle: SIMD3<Float> { center + SIMD3(0, size.y / 2, 0) }
    /// Half the box diagonal.
    var radius: Float { simd_length(size) / 2 }

    func local(_ p: SIMD3<Float>) -> SIMD3<Float> { rotation.inverse.act(p - center) }
    func world(_ p: SIMD3<Float>) -> SIMD3<Float> { rotation.act(p) + center }

    func contains(_ p: SIMD3<Float>, margin: Float = 0) -> Bool {
        let l = local(p)
        return abs(l.x) <= size.x / 2 + margin && abs(l.z) <= size.z / 2 + margin
            && l.y >= -margin && l.y <= size.y + margin
    }

    /// Distance from a point to the box surface, 0 inside.
    func distance(to p: SIMD3<Float>) -> Float {
        let l = local(p)
        let lo = SIMD3<Float>(-size.x / 2, 0, -size.z / 2)
        let hi = SIMD3<Float>(size.x / 2, size.y, size.z / 2)
        return simd_length(l - simd_clamp(l, lo, hi))
    }

    /// Where a point sits around the box: azimuth (radians, box frame) and elevation above the box middle.
    func bearing(of p: SIMD3<Float>) -> (azimuth: Double, elevation: Double) {
        let l = local(p)
        let flat = Double(simd_length(SIMD2(l.x, l.z)))
        return (Double(atan2(l.z, l.x)), atan2(Double(l.y - size.y / 2), max(flat, 0.001)))
    }

    /// The 8 corners in world space, bottom four first.
    var corners: [SIMD3<Float>] {
        let w = size.x / 2, d = size.z / 2, h = size.y
        return [SIMD3(-w, 0, -d), SIMD3(w, 0, -d), SIMD3(w, 0, d), SIMD3(-w, 0, d),
                SIMD3(-w, h, -d), SIMD3(w, h, -d), SIMD3(w, h, d), SIMD3(-w, h, d)].map(world)
    }

    static func sizeRange(for mode: CaptureMode) -> ClosedRange<Float> { mode == .car ? 0.5...8 : 0.04...2.5 }

    mutating func clampSize(for mode: CaptureMode) {
        let r = Self.sizeRange(for: mode)
        size = simd_clamp(size, SIMD3(repeating: r.lowerBound), SIMD3(repeating: r.upperBound))
    }
}

/// Finds the thing the user tapped and puts a snug box around it, using LiDAR mesh points.
enum BoxFitter {
    struct Limits {
        var cell: Float
        var reach: Float
        var maxSize: Float
        var seedRadius: Float
        var padding: Float
        var fallback: SIMD3<Float>
    }

    static func limits(for mode: CaptureMode) -> Limits {
        mode == .car
            ? Limits(cell: 0.06, reach: 5, maxSize: 7, seedRadius: 1.2, padding: 0.08, fallback: SIMD3(4.6, 1.5, 1.9))
            : Limits(cell: 0.02, reach: 1.2, maxSize: 1.6, seedRadius: 0.25, padding: 0.025, fallback: SIMD3(0.3, 0.3, 0.3))
    }

    /// Cars are about 3.6 to 5.5 m long, 1.6 to 2.2 m wide and 1.2 to 2.2 m tall. LiDAR often sees one side only,
    /// so grow a thin fit away from the phone, and trim an oversized one (a wall or a second car) around the tap.
    static func carShaped(_ fitted: ScanBox, hit: SIMD3<Float>, viewer: SIMD3<Float>?) -> ScanBox {
        var box = fitted
        let longIsX = box.size.x >= box.size.z
        let minimum = longIsX ? SIMD2<Float>(3.6, 1.6) : SIMD2<Float>(1.6, 3.6)
        let maximum = longIsX ? SIMD2<Float>(5.8, 2.4) : SIMD2<Float>(2.4, 5.8)
        let target = simd_clamp(SIMD2(box.size.x, box.size.z), minimum, maximum)
        let eye = viewer.map(box.local)
        let tap = box.local(hit)
        func place(_ size: Float, _ goal: Float, _ eyeAxis: Float?, _ tapAxis: Float) -> Float {
            if goal > size {
                // Grow away from the phone.
                guard let eyeAxis else { return 0 }
                return eyeAxis > 0 ? -(goal - size) / 2 : (goal - size) / 2
            }
            // Shrink around the tap, staying inside the old box.
            let room = (size - goal) / 2
            return min(room, max(-room, tapAxis))
        }
        let shift = SIMD3<Float>(place(box.size.x, target.x, eye?.x, tap.x), 0,
                                 place(box.size.z, target.y, eye?.z, tap.z))
        box.center = box.world(shift)
        box.size = SIMD3(target.x, min(2.4, max(box.size.y, 1.2)), target.y)
        return box
    }

    /// The mesh point the ray through the tap hits first, if one is close to the ray.
    static func pick(points: [SIMD3<Float>], origin: SIMD3<Float>, direction: SIMD3<Float>) -> SIMD3<Float>? {
        let d = simd_normalize(direction)
        var best: (t: Float, p: SIMD3<Float>)?
        for p in points {
            let v = p - origin
            let t = simd_dot(v, d)
            guard t > 0.05, t < 10 else { continue }
            let off = simd_length(v - d * t)
            guard off < max(0.012, t * 0.015) else { continue }
            if best == nil || t < best!.t { best = (t, p) }
        }
        return best?.p
    }

    /// The ground height under `hit`: the lowest points near it.
    static func groundHeight(points: [SIMD3<Float>], near hit: SIMD3<Float>, radius: Float) -> Float {
        var ys: [Float] = []
        for p in points where p.y <= hit.y + 0.02 {
            let dx = p.x - hit.x, dz = p.z - hit.z
            if dx * dx + dz * dz < radius * radius { ys.append(p.y) }
        }
        guard !ys.isEmpty else { return hit.y }
        ys.sort()
        return ys[min(ys.count - 1, ys.count / 20)]
    }

    /// `viewer` is where the phone is; for cars the box grows away from it to cover the side you can't see yet.
    static func fit(points: [SIMD3<Float>], hit: SIMD3<Float>, groundY: Float, mode: CaptureMode,
                    viewer: SIMD3<Float>? = nil) -> ScanBox {
        let lim = limits(for: mode)
        let floorCut = groundY + max(0.012, lim.cell * 0.6)
        let fallback = ScanBox(center: SIMD3(hit.x, groundY, hit.z), size: lim.fallback)

        func key(_ x: Float, _ z: Float) -> SIMD2<Int32> {
            SIMD2(Int32((x / lim.cell).rounded(.down)), Int32((z / lim.cell).rounded(.down)))
        }
        var cells: [SIMD2<Int32>: [Int]] = [:]
        for (i, p) in points.enumerated() where p.y > floorCut && p.y < groundY + lim.maxSize {
            let dx = p.x - hit.x, dz = p.z - hit.z
            guard dx * dx + dz * dz <= lim.reach * lim.reach else { continue }
            cells[key(p.x, p.z), default: []].append(i)
        }
        guard !cells.isEmpty else { return fallback }

        let hitKey = key(hit.x, hit.z)
        func gap(_ a: SIMD2<Int32>, _ b: SIMD2<Int32>) -> Int32 { max(abs(a.x - b.x), abs(a.y - b.y)) }
        let seed = cells.keys.min { gap($0, hitKey) < gap($1, hitKey) }!
        guard Float(gap(seed, hitKey)) * lim.cell <= lim.seedRadius else { return fallback }

        // Grow over touching cells. Objects bridge one empty cell so thin parts stay connected; cars don't,
        // so a wall or the next car doesn't get swallowed.
        let bridge = mode == .car ? 1 : 2
        let span = Int32((lim.maxSize / lim.cell).rounded(.up))
        var visited: Set<SIMD2<Int32>> = [seed]
        var queue = [seed]
        var head = 0
        while head < queue.count {
            let c = queue[head]
            head += 1
            for dx in -bridge...bridge {
                for dz in -bridge...bridge {
                    let n = SIMD2(c.x + Int32(dx), c.y + Int32(dz))
                    guard !visited.contains(n), cells[n] != nil, gap(n, seed) <= span else { continue }
                    visited.insert(n)
                    queue.append(n)
                }
            }
        }
        let chosen = visited.flatMap { cells[$0] ?? [] }.map { points[$0] }
        guard chosen.count >= 6 else { return fallback }

        // Turn the box to follow the object's long side.
        var mean = SIMD2<Float>(0, 0)
        for p in chosen { mean += SIMD2(p.x, p.z) }
        mean /= Float(chosen.count)
        var cxx: Float = 0, czz: Float = 0, cxz: Float = 0
        for p in chosen {
            let dx = p.x - mean.x, dz = p.z - mean.y
            cxx += dx * dx; czz += dz * dz; cxz += dx * dz
        }
        let theta = 0.5 * atan2(2 * cxz, cxx - czz)
        var box = ScanBox(center: SIMD3(mean.x, groundY, mean.y), size: .one, yaw: -theta)

        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for p in chosen {
            let l = box.local(p)
            lo = simd_min(lo, l)
            hi = simd_max(hi, l)
        }
        let mid = SIMD3<Float>((lo.x + hi.x) / 2, 0, (lo.z + hi.z) / 2)
        box.center = box.world(mid)
        box.center.y = groundY
        box.size = SIMD3(hi.x - lo.x + 2 * lim.padding, hi.y + lim.padding, hi.z - lo.z + 2 * lim.padding)
        if mode == .car { box = carShaped(box, hit: hit, viewer: viewer) }
        box.clampSize(for: mode)
        return box
    }
}

/// One saved photo from a LiDAR scan and the camera that took it.
struct ScanKeyframe: Codable, Equatable {
    var file: String
    /// Camera-to-world transform columns (ARKit camera: x right, y up, looking down -z).
    var columns: [SIMD4<Float>]
    var fx: Float, fy: Float, cx: Float, cy: Float
    var width: Float, height: Float
    /// LiDAR depth saved next to the photo (raw Float32 meters, row by row).
    var depthFile: String?
    var depthWidth: Int?
    var depthHeight: Int?
    /// Gravity in the iPhone's own axes (portrait: x right, y up, z out of the screen), in g.
    var gravity: SIMD3<Float>?

    var transform: simd_float4x4 { simd_float4x4(columns: (columns[0], columns[1], columns[2], columns[3])) }
    var position: SIMD3<Float> { SIMD3(columns[3].x, columns[3].y, columns[3].z) }

    init(file: String, transform: simd_float4x4, intrinsics: simd_float3x3, width: Float, height: Float) {
        self.file = file
        columns = [transform.columns.0, transform.columns.1, transform.columns.2, transform.columns.3]
        fx = intrinsics.columns.0.x
        fy = intrinsics.columns.1.y
        cx = intrinsics.columns.2.x
        cy = intrinsics.columns.2.y
        self.width = width
        self.height = height
        gravity = Self.deviceGravity(cameraTransform: transform)
    }

    /// ARKit's camera axes are the sensor's landscape axes: camera x is the phone's -y, camera y is the phone's x.
    static func deviceGravity(cameraTransform t: simd_float4x4) -> SIMD3<Float> {
        let r = simd_float3x3(SIMD3(t.columns.0.x, t.columns.0.y, t.columns.0.z),
                              SIMD3(t.columns.1.x, t.columns.1.y, t.columns.1.z),
                              SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z))
        let g = r.transpose * SIMD3<Float>(0, -1, 0)
        return SIMD3(g.y, -g.x, g.z)
    }

    /// Outline of the box as seen in this photo, padded, in pixels (y down). Nil if the box isn't fully in front.
    func maskOutline(for box: ScanBox, padding: Float = 0.06) -> [SIMD2<Float>]? {
        let view = transform.inverse
        var points: [SIMD2<Float>] = []
        for corner in box.corners {
            let c = view * SIMD4(corner, 1)
            let depth = -c.z
            guard depth > 0.05 else { return nil }
            points.append(SIMD2(fx * c.x / depth + cx, fy * -c.y / depth + cy))
        }
        let hull = ConvexHull.of(points)
        guard hull.count >= 3 else { return nil }
        var center = SIMD2<Float>(0, 0)
        for p in hull { center += p }
        center /= Float(hull.count)
        let grow = 1 + padding
        return hull.map { center + ($0 - center) * grow }
    }

    func projector() -> Projector { Projector(frame: self, view: transform.inverse) }

    struct Projector {
        let frame: ScanKeyframe
        let view: simd_float4x4

        /// Pixel position (y down) of a world point, nil when behind the camera or outside the photo.
        func project(_ p: SIMD3<Float>, margin: Float = 0) -> SIMD2<Float>? {
            let c = view * SIMD4(p, 1)
            let depth = -c.z
            guard depth > 0.05 else { return nil }
            let u = frame.fx * c.x / depth + frame.cx
            let v = frame.fy * -c.y / depth + frame.cy
            guard u >= margin, v >= margin, u < frame.width - margin, v < frame.height - margin else { return nil }
            return SIMD2(u, v)
        }
    }
}

/// Turns the raw LiDAR mesh into a clean model of just the boxed object.
enum MeshCutter {
    /// Positions come in world space; the result is in box space (ground at y = 0, centered).
    static func cut(positions: [SIMD3<Float>], indices: [UInt32], box: ScanBox,
                    floorMargin: Float = 0.01, weld: Float = 0.004, smoothing: Int = 2) -> MeshPart {
        let local = positions.map(box.local)
        let w = box.size.x / 2, d = box.size.z / 2, h = box.size.y
        func inside(_ p: SIMD3<Float>) -> Bool { abs(p.x) <= w && abs(p.z) <= d && p.y >= -0.02 && p.y <= h }

        var map: [SIMD3<Int32>: UInt32] = [:]
        var welded: [SIMD3<Float>] = []
        var counts: [Float] = []
        func vertex(_ p: SIMD3<Float>) -> UInt32 {
            let k = SIMD3(Int32((p.x / weld).rounded()), Int32((p.y / weld).rounded()), Int32((p.z / weld).rounded()))
            if let i = map[k] {
                welded[Int(i)] += p
                counts[Int(i)] += 1
                return i
            }
            let i = UInt32(welded.count)
            map[k] = i
            welded.append(p)
            counts.append(1)
            return i
        }

        var tris: [UInt32] = []
        var t = 0
        while t + 2 < indices.count {
            let a = local[Int(indices[t])], b = local[Int(indices[t + 1])], c = local[Int(indices[t + 2])]
            t += 3
            guard inside(a), inside(b), inside(c) else { continue }
            // Drop the floor or table under the object.
            if a.y < floorMargin && b.y < floorMargin && c.y < floorMargin { continue }
            let ia = vertex(a), ib = vertex(b), ic = vertex(c)
            guard ia != ib, ib != ic, ia != ic else { continue }
            tris += [ia, ib, ic]
        }
        for i in welded.indices { welded[i] /= counts[i] }

        tris = largestPieces(tris, vertexCount: welded.count)
        var part = MeshOps.compacted(MeshPart(name: "scan", positions: welded, indices: tris), indices: tris)
        for _ in 0..<smoothing { part.positions = taubin(part.positions, indices: part.indices) }
        part.indices = orientedOutward(part.positions, indices: part.indices)
        part.recomputeNormals()
        part.material = SurfaceMaterial(baseColor: SIMD4(0.8, 0.8, 0.8, 1), metallic: 0, roughness: 0.7, doubleSided: true)
        return part
    }

    /// Flips the winding when most faces point into the object, so faces show from outside.
    static func orientedOutward(_ positions: [SIMD3<Float>], indices: [UInt32]) -> [UInt32] {
        guard !positions.isEmpty else { return indices }
        var center = SIMD3<Float>(0, 0, 0)
        for p in positions { center += p }
        center /= Float(positions.count)
        var score: Float = 0
        var i = 0
        while i + 2 < indices.count {
            let a = positions[Int(indices[i])], b = positions[Int(indices[i + 1])], c = positions[Int(indices[i + 2])]
            score += simd_dot(simd_cross(b - a, c - a), (a + b + c) / 3 - center)
            i += 3
        }
        guard score < 0 else { return indices }
        var out = indices
        i = 0
        while i + 2 < out.count { out.swapAt(i + 1, i + 2); i += 3 }
        return out
    }

    /// Keeps the main object and drops small floating scraps.
    static func largestPieces(_ tris: [UInt32], vertexCount: Int) -> [UInt32] {
        guard !tris.isEmpty else { return [] }
        var parent = Array(0..<vertexCount)
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[ra] = rb }
        }
        var i = 0
        while i + 2 < tris.count {
            union(Int(tris[i]), Int(tris[i + 1]))
            union(Int(tris[i]), Int(tris[i + 2]))
            i += 3
        }
        var size: [Int: Int] = [:]
        i = 0
        while i + 2 < tris.count { size[find(Int(tris[i])), default: 0] += 1; i += 3 }
        let largest = size.values.max() ?? 0
        let keep = Set(size.filter { $0.value >= max(8, largest / 20) }.keys)
        var out: [UInt32] = []
        i = 0
        while i + 2 < tris.count {
            if keep.contains(find(Int(tris[i]))) { out += [tris[i], tris[i + 1], tris[i + 2]] }
            i += 3
        }
        return out
    }

    /// One shrink and grow step of Taubin smoothing: removes LiDAR noise without shrinking the model.
    static func taubin(_ positions: [SIMD3<Float>], indices: [UInt32]) -> [SIMD3<Float>] {
        var neighbors = [Set<Int>](repeating: [], count: positions.count)
        var i = 0
        while i + 2 < indices.count {
            let a = Int(indices[i]), b = Int(indices[i + 1]), c = Int(indices[i + 2])
            neighbors[a].formUnion([b, c]); neighbors[b].formUnion([a, c]); neighbors[c].formUnion([a, b])
            i += 3
        }
        func step(_ p: [SIMD3<Float>], _ k: Float) -> [SIMD3<Float>] {
            p.indices.map { v in
                guard !neighbors[v].isEmpty else { return p[v] }
                var avg = SIMD3<Float>(0, 0, 0)
                for n in neighbors[v] { avg += p[n] }
                avg /= Float(neighbors[v].count)
                return p[v] + k * (avg - p[v])
            }
        }
        return step(step(positions, 0.5), -0.53)
    }
}

/// Paints the scanned mesh with colors from the scan's photos, into one texture.
enum AtlasBaker {
    struct Layout {
        var atlasSize: Int
        var cell: Int
        var perRow: Int
    }

    static func layout(triangles: Int, maxAtlas: Int = 4096) -> Layout {
        let cells = max(1, (triangles + 1) / 2)
        let perRow = Int(Double(cells).squareRoot().rounded(.up))
        var size = 1024
        while size < maxAtlas && size / perRow < 8 { size *= 2 }
        return Layout(atlasSize: size, cell: max(3, size / perRow), perRow: perRow)
    }

    /// Pixel corners (y down) of a triangle's spot in the atlas. Two triangles share each square cell.
    static func corners(triangle t: Int, layout: Layout) -> [SIMD2<Float>] {
        let cell = t / 2, s = Float(layout.cell)
        let x0 = Float((cell % layout.perRow) * layout.cell), y0 = Float((cell / layout.perRow) * layout.cell)
        if t % 2 == 0 {
            return [SIMD2(x0 + 0.5, y0 + 0.5), SIMD2(x0 + s - 1.5, y0 + 0.5), SIMD2(x0 + 0.5, y0 + s - 1.5)]
        }
        return [SIMD2(x0 + s - 0.5, y0 + 1.5), SIMD2(x0 + s - 0.5, y0 + s - 0.5), SIMD2(x0 + 1.5, y0 + s - 0.5)]
    }

    /// Gives every triangle its own vertices and atlas spot.
    static func unwrap(_ part: MeshPart, layout: Layout) -> MeshPart {
        var out = MeshPart(name: part.name, positions: [], indices: [])
        out.material = part.material
        let size = Float(layout.atlasSize)
        for t in 0..<part.triangleCount {
            let c = corners(triangle: t, layout: layout)
            for k in 0..<3 {
                let v = Int(part.indices[t * 3 + k])
                out.positions.append(part.positions[v])
                if part.hasNormals { out.normals.append(part.normals[v]) }
                out.uvs.append(SIMD2(c[k].x / size, 1 - c[k].y / size))
                out.indices.append(UInt32(t * 3 + k))
            }
        }
        return out
    }

    /// The photo that sees each triangle best, or -1.
    static func bestViews(_ part: MeshPart, toWorld: (SIMD3<Float>) -> SIMD3<Float>,
                          views: [ScanKeyframe.Projector]) -> [Int] {
        (0..<part.triangleCount).map { t in
            let p = (0..<3).map { toWorld(part.positions[Int(part.indices[t * 3 + $0])]) }
            let n3 = simd_cross(p[1] - p[0], p[2] - p[0])
            guard simd_length(n3) > 1e-12 else { return -1 }
            let n = simd_normalize(n3)
            let center = (p[0] + p[1] + p[2]) / 3
            var best = -1
            var bestScore: Float = 0.15
            for (i, view) in views.enumerated() {
                let toCam = view.frame.position - center
                let dist = simd_length(toCam)
                guard dist > 0.05 else { continue }
                let score = simd_dot(n, toCam / dist) / (1 + dist * 0.1)
                guard score > bestScore, p.allSatisfy({ view.project($0, margin: 4) != nil }) else { continue }
                best = i
                bestScore = score
            }
            return best
        }
    }

    /// Bakes the texture for an unwrapped part. `image` loads a photo by keyframe index, once per photo.
    static func bake(_ part: MeshPart, layout: Layout, toWorld: (SIMD3<Float>) -> SIMD3<Float>,
                     views: [ScanKeyframe.Projector], image: (Int) -> TextureSampler?) -> CGImage? {
        let size = layout.atlasSize
        var pixels = [UInt8](repeating: 150, count: size * size * 4)
        let best = bestViews(part, toWorld: toWorld, views: views)
        var byView: [Int: [Int]] = [:]
        for (t, v) in best.enumerated() where v >= 0 { byView[v, default: []].append(t) }

        for (v, triangles) in byView {
            guard let sampler = image(v) else { continue }
            let view = views[v]
            for t in triangles {
                let c = corners(triangle: t, layout: layout)
                let w = (0..<3).map { toWorld(part.positions[t * 3 + $0]) }
                let minX = max(0, Int((c.map(\.x).min()! - 1).rounded(.down)))
                let maxX = min(size - 1, Int((c.map(\.x).max()! + 1).rounded(.up)))
                let minY = max(0, Int((c.map(\.y).min()! - 1).rounded(.down)))
                let maxY = min(size - 1, Int((c.map(\.y).max()! + 1).rounded(.up)))
                guard minX <= maxX, minY <= maxY else { continue }
                for y in minY...maxY {
                    for x in minX...maxX {
                        let raw = barycentric(SIMD2(Float(x) + 0.5, Float(y) + 0.5), c)
                        // Paint the triangle plus a pixel of bleed, never the other triangle in the cell.
                        guard raw.min() >= -1.5 / Float(layout.cell) else { continue }
                        var b = simd_max(raw, .zero)
                        b /= max(b.x + b.y + b.z, 1e-6)
                        let world = w[0] * b.x + w[1] * b.y + w[2] * b.z
                        guard let px = view.project(world) else { continue }
                        let color = sampler.color(at: SIMD2(px.x / view.frame.width, 1 - px.y / view.frame.height))
                        let o = (y * size + x) * 4
                        pixels[o] = UInt8(color.x * 255)
                        pixels[o + 1] = UInt8(color.y * 255)
                        pixels[o + 2] = UInt8(color.z * 255)
                    }
                }
            }
        }
        for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 255 }
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Barycentric weights of a point; negative outside the triangle.
    static func barycentric(_ p: SIMD2<Float>, _ c: [SIMD2<Float>]) -> SIMD3<Float> {
        let v0 = c[1] - c[0], v1 = c[2] - c[0], v2 = p - c[0]
        let den = v0.x * v1.y - v1.x * v0.y
        guard abs(den) > 1e-9 else { return SIMD3(1, 0, 0) }
        let b = (v2.x * v1.y - v1.x * v2.y) / den
        let g = (v0.x * v2.y - v2.x * v0.y) / den
        return SIMD3(1 - b - g, b, g)
    }
}

/// Plain words on what to fix while scanning, worst problem first.
struct ScanAdvice: Equatable {
    enum Level { case good, warn, stop }
    var level: Level
    var text: String
    var symbol: String
}

struct ScanConditions {
    enum Tracking { case normal, starting, tooFast, featureless, relocalizing, unavailable }

    var tracking: Tracking = .normal
    var lux: Float?
    /// Gap between the phone and the box surface, in meters.
    var gap: Float?
    var boxOnScreen: Bool?
    /// Phone speed in m/s and turn speed in rad/s.
    var speed: Float = 0
    var turnRate: Float = 0
    var mode: CaptureMode = .object
}

enum ScanGuide {
    static func range(for mode: CaptureMode) -> ClosedRange<Float> { mode == .car ? 0.6...3.5 : 0.18...1.1 }

    static func advise(_ c: ScanConditions) -> ScanAdvice {
        switch c.tracking {
        case .unavailable: return ScanAdvice(level: .stop, text: "Camera lost track. Hold still", symbol: "exclamationmark.triangle.fill")
        case .starting: return ScanAdvice(level: .warn, text: "Move the phone slowly side to side", symbol: "arrow.left.and.right")
        case .relocalizing: return ScanAdvice(level: .warn, text: "Point back where you started", symbol: "arrow.uturn.backward")
        case .tooFast: return ScanAdvice(level: .warn, text: "Slow down", symbol: "tortoise.fill")
        default: break
        }
        if c.speed > 0.7 || c.turnRate > 1.3 { return ScanAdvice(level: .warn, text: "Slow down", symbol: "tortoise.fill") }
        if let lux = c.lux {
            if lux < 120 { return ScanAdvice(level: .stop, text: "Too dark. Turn on a light", symbol: "lightbulb.slash.fill") }
            if lux < 350 { return ScanAdvice(level: .warn, text: "A bit dark. More light helps", symbol: "lightbulb.fill") }
        }
        if c.tracking == .featureless {
            return ScanAdvice(level: .warn, text: "Aim at the object, not a blank surface", symbol: "viewfinder")
        }
        if c.boxOnScreen == false { return ScanAdvice(level: .warn, text: "Turn back toward the box", symbol: "scope") }
        if let gap = c.gap {
            let r = range(for: c.mode)
            if gap < r.lowerBound { return ScanAdvice(level: .warn, text: "Step back a little", symbol: "arrow.down.forward.and.arrow.up.backward") }
            if gap > r.upperBound { return ScanAdvice(level: .warn, text: "Move closer", symbol: "arrow.up.backward.and.arrow.down.forward") }
        }
        return ScanAdvice(level: .good, text: "Looking good", symbol: "checkmark.circle.fill")
    }
}

/// The laps a LiDAR scan walks through.
struct ScanLap: Equatable {
    var title: String
    var hint: String

    static func laps(for mode: CaptureMode) -> [ScanLap] {
        if mode == .car {
            return CarLap.allCases.map { ScanLap(title: $0.title, hint: $0.hint) }
        }
        return [
            ScanLap(title: "Lap 1 · Around it", hint: "Walk slowly around it with the phone at its height."),
            ScanLap(title: "Lap 2 · From above", hint: "Raise the phone and tilt it down so the top shows."),
        ]
    }
}

enum ConvexHull {
    /// Monotone chain, counterclockwise in y-up terms.
    static func of(_ points: [SIMD2<Float>]) -> [SIMD2<Float>] {
        let p = points.sorted { $0.x != $1.x ? $0.x < $1.x : $0.y < $1.y }
        guard p.count > 2 else { return p }
        func cross(_ o: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [SIMD2<Float>] = []
        for q in p {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], q) <= 0 { lower.removeLast() }
            lower.append(q)
        }
        var upper: [SIMD2<Float>] = []
        for q in p.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], q) <= 0 { upper.removeLast() }
            upper.append(q)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }
}
