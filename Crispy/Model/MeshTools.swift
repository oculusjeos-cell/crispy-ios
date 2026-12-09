import Foundation
import simd

/// One step cleanup and reshaping tools for a scan's geometry, in the scan's own frame.
enum MeshTools {
    // MARK: Normals

    /// Smooth normals that agree across UV seams.
    static func refreshNormals(_ model: inout CrispyModel) {
        guard model.vertexCount > 0 else { return }
        let mesh = WeldedMesh(model)
        mesh.write(to: &model, normals: mesh.normals())
    }

    // MARK: Keep and delete

    /// Keeps the triangles for which `keep` returns true. Triangles are numbered across all parts in order.
    static func keepTriangles(_ model: CrispyModel, where keep: (Int) -> Bool) -> CrispyModel {
        var out = model
        var global = 0
        for pi in model.parts.indices {
            let part = model.parts[pi]
            var kept: [UInt32] = []
            kept.reserveCapacity(part.indices.count)
            var i = 0
            while i + 2 < part.indices.count {
                if keep(global) { kept += [part.indices[i], part.indices[i + 1], part.indices[i + 2]] }
                global += 1
                i += 3
            }
            if kept.count != part.indices.count { out.parts[pi] = MeshOps.compacted(part, indices: kept) }
        }
        return out
    }

    static func deleteTriangles(_ model: CrispyModel, _ selection: Set<Int>) -> CrispyModel {
        keepTriangles(model) { !selection.contains($0) }
    }

    static func keepOnly(_ model: CrispyModel, _ selection: Set<Int>) -> CrispyModel {
        keepTriangles(model) { selection.contains($0) }
    }

    /// Removes floating bits: every connected piece smaller than `fraction` of the biggest one.
    static func removeLooseBits(_ model: CrispyModel, fraction: Float = 0.03) -> (model: CrispyModel, removed: Int) {
        let mesh = WeldedMesh(model)
        let (of, sizes) = mesh.components()
        guard let biggest = sizes.max(), sizes.count > 1 else { return (model, 0) }
        let minimum = max(1, Int(Float(biggest) * fraction))
        let out = keepTriangles(model) { sizes[Int(of[$0])] >= minimum }
        return (out, model.triangleCount - out.triangleCount)
    }

    /// Triangles of the connected piece under each of the given triangles.
    static func connected(_ model: CrispyModel, to seeds: Set<Int>) -> Set<Int> {
        let mesh = WeldedMesh(model)
        let (of, _) = mesh.components()
        let pieces = Set(seeds.compactMap { $0 < of.count ? of[$0] : nil })
        var out = Set<Int>()
        for (t, c) in of.enumerated() where pieces.contains(c) { out.insert(t) }
        return out
    }

    // MARK: Duplicate

    /// Copies the given triangles inside their own parts, placing each copied vertex at `place(position)`.
    /// Returns the new model and the copy's triangle numbers.
    static func duplicate(_ model: CrispyModel, _ selection: Set<Int>,
                          place: (SIMD3<Float>) -> SIMD3<Float>) -> (model: CrispyModel, copy: Set<Int>) {
        var out = model
        var copyLocal: [[Int]] = Array(repeating: [], count: model.parts.count)
        var global = 0
        for pi in model.parts.indices {
            let src = model.parts[pi]
            var picked: [UInt32] = []
            var i = 0
            while i + 2 < src.indices.count {
                if selection.contains(global) { picked += [src.indices[i], src.indices[i + 1], src.indices[i + 2]] }
                global += 1
                i += 3
            }
            guard !picked.isEmpty else { continue }
            var copy = MeshOps.compacted(src, indices: picked)
            copy.positions = copy.positions.map(place)
            var part = src
            let base = UInt32(part.positions.count)
            let firstTriangle = part.triangleCount
            part.positions += copy.positions
            if src.hasNormals { part.normals += copy.normals }
            if src.hasUVs { part.uvs += copy.uvs }
            if src.hasColors { part.colors += copy.colors }
            part.indices += copy.indices.map { $0 + base }
            copyLocal[pi] = Array(firstTriangle..<part.triangleCount)
            out.parts[pi] = part
        }
        var result = Set<Int>()
        var offset = 0
        for pi in out.parts.indices {
            for t in copyLocal[pi] { result.insert(offset + t) }
            offset += out.parts[pi].triangleCount
        }
        refreshNormals(&out)
        return (out, result)
    }

    // MARK: Smooth

    /// Taubin smoothing: rounds off scan noise without shrinking the model.
    static func smooth(_ model: CrispyModel, iterations: Int = 3, only selection: Set<Int>? = nil) -> CrispyModel {
        var mesh = WeldedMesh(model)
        var movable: [Bool]? = nil
        if let selection, !selection.isEmpty {
            var flags = [Bool](repeating: false, count: mesh.count)
            for t in selection where t < mesh.triangles.count {
                let tri = mesh.triangles[t]
                flags[Int(tri.x)] = true; flags[Int(tri.y)] = true; flags[Int(tri.z)] = true
            }
            movable = flags
        }
        for _ in 0..<max(1, iterations) {
            for factor: Float in [0.5, -0.53] {
                let snapshot = mesh.positions
                for v in 0..<mesh.count {
                    if let movable, !movable[v] { continue }
                    let range = mesh.neighborRange(v)
                    guard !range.isEmpty else { continue }
                    var avg = SIMD3<Float>.zero
                    for k in range { avg += snapshot[Int(mesh.neighbors[k])] }
                    avg /= Float(range.count)
                    mesh.positions[v] = snapshot[v] + (avg - snapshot[v]) * factor
                }
            }
        }
        var out = model
        mesh.write(to: &out, normals: mesh.normals())
        return out
    }

    // MARK: Fill holes

    /// Closes open holes with a fan of triangles. Holes with more than `maxEdges` edges are left open.
    static func fillHoles(_ model: CrispyModel, maxEdges: Int = 100_000) -> (model: CrispyModel, filled: Int) {
        let mesh = WeldedMesh(model)
        let loops = mesh.boundaryLoops().filter { $0.count <= maxEdges }
        guard !loops.isEmpty else { return (model, 0) }
        var out = model
        for loop in loops {
            let pi = Int(mesh.trianglePart[Int(loop[0].triangle)])
            var part = out.parts[pi]
            let partStart = mesh.partOffsets[pi]
            let partEnd = partStart + model.parts[pi].positions.count
            var localOf: [Int32: UInt32] = [:]
            var centroid = SIMD3<Float>.zero
            var uvSum = SIMD2<Float>.zero
            var colorSum = SIMD4<Float>.zero
            for step in loop {
                let w = step.from
                let p = mesh.positions[Int(w)]
                centroid += p
                // Reuse the vertex if this part already has it, else add a copy.
                var local: UInt32?
                for m in mesh.memberRange(Int(w)) {
                    let g = Int(mesh.members[m])
                    if g >= partStart && g < partEnd { local = UInt32(g - partStart); break }
                }
                if local == nil {
                    local = UInt32(part.positions.count)
                    part.positions.append(p)
                    if part.hasNormals || !part.normals.isEmpty { part.normals.append(SIMD3(0, 1, 0)) }
                    if !part.uvs.isEmpty { part.uvs.append(.zero) }
                    if !part.colors.isEmpty { part.colors.append(SIMD4(1, 1, 1, 1)) }
                }
                let l = Int(local!)
                if part.uvs.count == part.positions.count { uvSum += part.uvs[l] }
                if part.colors.count == part.positions.count { colorSum += part.colors[l] }
                localOf[w] = local!
            }
            let n = Float(loop.count)
            let center = UInt32(part.positions.count)
            part.positions.append(centroid / n)
            if part.normals.count == part.positions.count - 1 { part.normals.append(SIMD3(0, 1, 0)) }
            if part.uvs.count == part.positions.count - 1 { part.uvs.append(uvSum / n) }
            if part.colors.count == part.positions.count - 1 { part.colors.append(colorSum / n) }
            for step in loop {
                guard let a = localOf[step.from], let b = localOf[step.to] else { continue }
                part.indices += [b, a, center]
            }
            out.parts[pi] = part
        }
        refreshNormals(&out)
        return (out, loops.count)
    }

    // MARK: Subdivide

    /// Splits every triangle into four. Gives brushes more surface to work with.
    static func subdivide(_ model: CrispyModel, only selection: Set<Int>? = nil) -> CrispyModel {
        var out = model
        var global = 0
        for pi in model.parts.indices {
            var part = model.parts[pi]
            let src = model.parts[pi]
            var midpoints: [UInt64: UInt32] = [:]
            func midpoint(_ a: UInt32, _ b: UInt32) -> UInt32 {
                let key = UInt64(min(a, b)) << 32 | UInt64(max(a, b))
                if let existing = midpoints[key] { return existing }
                let id = UInt32(part.positions.count)
                part.positions.append((src.positions[Int(a)] + src.positions[Int(b)]) / 2)
                if src.hasNormals {
                    let n = src.normals[Int(a)] + src.normals[Int(b)]
                    part.normals.append(simd_length(n) > 1e-9 ? simd_normalize(n) : src.normals[Int(a)])
                }
                if src.hasUVs { part.uvs.append((src.uvs[Int(a)] + src.uvs[Int(b)]) / 2) }
                if src.hasColors { part.colors.append((src.colors[Int(a)] + src.colors[Int(b)]) / 2) }
                midpoints[key] = id
                return id
            }
            var indices: [UInt32] = []
            indices.reserveCapacity(src.indices.count * 4)
            var i = 0
            while i + 2 < src.indices.count {
                let a = src.indices[i], b = src.indices[i + 1], c = src.indices[i + 2]
                if selection == nil || selection!.contains(global) {
                    let ab = midpoint(a, b), bc = midpoint(b, c), ca = midpoint(c, a)
                    indices += [a, ab, ca, ab, b, bc, ca, bc, c, ab, bc, ca]
                } else {
                    indices += [a, b, c]
                }
                global += 1
                i += 3
            }
            part.indices = indices
            out.parts[pi] = part
        }
        return out
    }

    // MARK: Mirror

    /// Mirror plane for the edited frame: the model's left and right halves meet at x = 0 of the edited view,
    /// which in the rotated scan is x = -offset.x.
    static func mirrorPoint(_ p: SIMD3<Float>, frame: EditFrame) -> SIMD3<Float> {
        var q = frame.rotation.act(p)
        q.x = -2 * frame.offset.x - q.x
        return frame.rotation.inverse.act(q)
    }

    static func mirrorDirection(_ n: SIMD3<Float>, frame: EditFrame) -> SIMD3<Float> {
        var q = frame.rotation.act(n)
        q.x = -q.x
        return frame.rotation.inverse.act(q)
    }

    /// Flips the model left to right.
    static func flip(_ model: CrispyModel, frame: EditFrame) -> CrispyModel {
        var out = model
        for pi in out.parts.indices {
            var part = out.parts[pi]
            part.positions = part.positions.map { mirrorPoint($0, frame: frame) }
            if part.hasNormals { part.normals = part.normals.map { mirrorDirection($0, frame: frame) } }
            var i = 0
            while i + 2 < part.indices.count {
                part.indices.swapAt(i + 1, i + 2)
                i += 3
            }
            out.parts[pi] = part
        }
        return out
    }

    /// Makes both sides match by copying one half onto the other. `keepRight` keeps the +x half of the edited view.
    static func symmetrize(_ model: CrispyModel, frame: EditFrame, keepRight: Bool) -> CrispyModel {
        let plane = -frame.offset.x
        let s: Float = keepRight ? 1 : -1
        let mesh = WeldedMesh(model)
        let rotated = mesh.positions.map { frame.rotation.act($0) }
        // Which triangles stay, and which welded vertices sit on the cut (used by kept and dropped triangles).
        var keep = [Bool](repeating: false, count: mesh.triangles.count)
        var usedByKept = [Bool](repeating: false, count: mesh.count)
        var usedByDropped = [Bool](repeating: false, count: mesh.count)
        for (t, tri) in mesh.triangles.enumerated() {
            let cx = (rotated[Int(tri.x)].x + rotated[Int(tri.y)].x + rotated[Int(tri.z)].x) / 3
            let kept = s * (cx - plane) >= 0
            keep[t] = kept
            for v in [tri.x, tri.y, tri.z] {
                if kept { usedByKept[Int(v)] = true } else { usedByDropped[Int(v)] = true }
            }
        }
        // Pull the cut onto the plane so both halves meet without a gap.
        var onPlane = [Bool](repeating: false, count: mesh.count)
        var snapped = mesh.positions
        for v in 0..<mesh.count where usedByKept[v] && (usedByDropped[v] || s * (rotated[v].x - plane) < 0) {
            var q = rotated[v]
            q.x = plane
            snapped[v] = frame.rotation.inverse.act(q)
            onPlane[v] = true
        }
        var out = model
        var global = 0
        for pi in model.parts.indices {
            var part = model.parts[pi]
            let base = mesh.partOffsets[pi]
            for i in part.positions.indices { part.positions[i] = snapped[Int(mesh.weldOf[base + i])] }
            var kept: [UInt32] = []
            var i = 0
            while i + 2 < part.indices.count {
                if keep[global] { kept += [part.indices[i], part.indices[i + 1], part.indices[i + 2]] }
                global += 1
                i += 3
            }
            // Remember which compacted vertices lie on the plane: their mirror is themselves.
            var flags: [Bool] = []
            var seen = [Bool](repeating: false, count: part.positions.count)
            for index in kept where !seen[Int(index)] {
                seen[Int(index)] = true
                flags.append(onPlane[Int(mesh.weldOf[base + Int(index)])])
            }
            let half = MeshOps.compacted(part, indices: kept)
            var mirrored = flip(CrispyModel(parts: [half]), frame: frame).parts[0]
            for (v, flag) in flags.enumerated() where flag && v < mirrored.positions.count {
                mirrored.positions[v] = half.positions[v]
            }
            let offset = UInt32(half.positions.count)
            var merged = half
            merged.positions += mirrored.positions
            if half.hasNormals { merged.normals += mirrored.normals }
            if half.hasUVs { merged.uvs += mirrored.uvs }
            if half.hasColors { merged.colors += mirrored.colors }
            merged.indices += mirrored.indices.map { $0 + offset }
            out.parts[pi] = merged
        }
        refreshNormals(&out)
        return out
    }

    // MARK: Simplify

    /// Fewer triangles by collapsing the shortest edges first. Open edges and UV seams stay where they are, so
    /// the texture keeps lining up. `ratio` is the share of triangles to keep.
    static func simplify(_ model: CrispyModel, ratio: Float) -> CrispyModel {
        var out = model
        for pi in model.parts.indices where model.parts[pi].triangleCount > 8 {
            out.parts[pi] = simplify(model.parts[pi], target: max(4, Int(Float(model.parts[pi].triangleCount) * ratio)))
        }
        MeshTools.refreshNormals(&out)
        return out
    }

    private struct Candidate: Comparable {
        var cost: Float
        var a: Int32
        var b: Int32
        var versionA: Int32
        var versionB: Int32
        static func < (l: Candidate, r: Candidate) -> Bool { l.cost < r.cost }
    }

    static func simplify(_ part: MeshPart, target: Int) -> MeshPart {
        let vertexCount = part.positions.count
        var positions = part.positions
        var uvs = part.uvs
        var colors = part.colors
        let hasUVs = part.hasUVs, hasColors = part.hasColors
        var tris: [SIMD3<Int32>] = []
        tris.reserveCapacity(part.triangleCount)
        var i = 0
        while i + 2 < part.indices.count {
            tris.append(SIMD3(Int32(part.indices[i]), Int32(part.indices[i + 1]), Int32(part.indices[i + 2])))
            i += 3
        }
        var triAlive = [Bool](repeating: true, count: tris.count)
        var aliveCount = tris.count
        var vertexTris = [[Int32]](repeating: [], count: vertexCount)
        for (t, tri) in tris.enumerated() {
            vertexTris[Int(tri.x)].append(Int32(t)); vertexTris[Int(tri.y)].append(Int32(t)); vertexTris[Int(tri.z)].append(Int32(t))
        }
        // Edges used by one triangle are open edges or texture seams: lock their vertices.
        var edgeUse: [Int64: Int32] = [:]
        edgeUse.reserveCapacity(tris.count * 3)
        @inline(__always) func key(_ a: Int32, _ b: Int32) -> Int64 { Int64(min(a, b)) << 32 | Int64(max(a, b)) }
        for tri in tris { for (a, b) in [(tri.x, tri.y), (tri.y, tri.z), (tri.z, tri.x)] { edgeUse[key(a, b), default: 0] += 1 } }
        var locked = [Bool](repeating: false, count: vertexCount)
        for (k, count) in edgeUse where count != 2 {
            locked[Int(k >> 32)] = true
            locked[Int(k & 0xFFFF_FFFF)] = true
        }
        var alive = [Bool](repeating: true, count: vertexCount)
        var version = [Int32](repeating: 0, count: vertexCount)
        var heap = Heap<Candidate>()
        for k in edgeUse.keys {
            let a = Int32(k >> 32), b = Int32(truncatingIfNeeded: k & 0xFFFF_FFFF)
            if locked[Int(a)] && locked[Int(b)] { continue }
            heap.push(Candidate(cost: simd_distance_squared(positions[Int(a)], positions[Int(b)]), a: a, b: b, versionA: 0, versionB: 0))
        }

        func neighbors(_ v: Int32) -> Set<Int32> {
            var s = Set<Int32>()
            for t in vertexTris[Int(v)] where triAlive[Int(t)] {
                let tri = tris[Int(t)]
                s.insert(tri.x); s.insert(tri.y); s.insert(tri.z)
            }
            s.remove(v)
            return s
        }

        while aliveCount > target, let c = heap.pop() {
            var a = c.a, b = c.b
            guard alive[Int(a)], alive[Int(b)], version[Int(a)] == c.versionA, version[Int(b)] == c.versionB else { continue }
            // a is removed and b is kept; never remove a locked vertex.
            if locked[Int(a)] { swap(&a, &b) }
            if locked[Int(a)] { continue }
            let newPosition = locked[Int(b)] ? positions[Int(b)] : (positions[Int(a)] + positions[Int(b)]) / 2
            let shared = vertexTris[Int(a)].filter { t in
                guard triAlive[Int(t)] else { return false }
                let tri = tris[Int(t)]
                return tri.x == b || tri.y == b || tri.z == b
            }
            guard !shared.isEmpty else { continue }
            if neighbors(a).intersection(neighbors(b)).count != shared.count { continue }
            // Reject collapses that would fold a triangle over.
            var folds = false
            for t in vertexTris[Int(a)] where triAlive[Int(t)] && !shared.contains(t) {
                let tri = tris[Int(t)]
                let p = [tri.x, tri.y, tri.z].map { positions[Int($0)] }
                let q = [tri.x, tri.y, tri.z].map { $0 == a ? newPosition : positions[Int($0)] }
                let before = simd_cross(p[1] - p[0], p[2] - p[0])
                let after = simd_cross(q[1] - q[0], q[2] - q[0])
                if simd_dot(before, after) <= 0.05 * simd_length(before) * simd_length(after) { folds = true; break }
            }
            if folds { continue }
            if !locked[Int(b)] {
                if hasUVs { uvs[Int(b)] = (uvs[Int(a)] + uvs[Int(b)]) / 2 }
                if hasColors { colors[Int(b)] = (colors[Int(a)] + colors[Int(b)]) / 2 }
            }
            positions[Int(b)] = newPosition
            for t in shared { triAlive[Int(t)] = false; aliveCount -= 1 }
            for t in vertexTris[Int(a)] where triAlive[Int(t)] {
                var tri = tris[Int(t)]
                if tri.x == a { tri.x = b }
                if tri.y == a { tri.y = b }
                if tri.z == a { tri.z = b }
                tris[Int(t)] = tri
                vertexTris[Int(b)].append(t)
            }
            vertexTris[Int(b)].removeAll { !triAlive[Int($0)] }
            vertexTris[Int(a)] = []
            alive[Int(a)] = false
            version[Int(b)] += 1
            for n in neighbors(b) where !(locked[Int(n)] && locked[Int(b)]) {
                heap.push(Candidate(cost: simd_distance_squared(positions[Int(b)], positions[Int(n)]), a: b, b: n,
                                    versionA: version[Int(b)], versionB: version[Int(n)]))
            }
        }

        var src = part
        src.positions = positions
        if hasUVs { src.uvs = uvs }
        if hasColors { src.colors = colors }
        var indices: [UInt32] = []
        indices.reserveCapacity(aliveCount * 3)
        for (t, tri) in tris.enumerated() where triAlive[t] {
            indices += [UInt32(tri.x), UInt32(tri.y), UInt32(tri.z)]
        }
        return MeshOps.compacted(src, indices: indices)
    }
}

/// Binary min heap.
struct Heap<Element: Comparable> {
    private var items: [Element] = []

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }

    mutating func push(_ e: Element) {
        items.append(e)
        var i = items.count - 1
        while i > 0 {
            let parent = (i - 1) / 2
            if items[i] < items[parent] { items.swapAt(i, parent); i = parent } else { break }
        }
    }

    mutating func pop() -> Element? {
        guard !items.isEmpty else { return nil }
        items.swapAt(0, items.count - 1)
        let top = items.removeLast()
        var i = 0
        while true {
            let l = 2 * i + 1, r = l + 1
            var m = i
            if l < items.count && items[l] < items[m] { m = l }
            if r < items.count && items[r] < items[m] { m = r }
            if m == i { break }
            items.swapAt(i, m)
            i = m
        }
        return top
    }
}
