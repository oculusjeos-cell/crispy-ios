import Foundation
import simd

/// A model's vertices welded by position across UV seams and parts, with neighbors and triangles in welded ids.
/// Scans repeat a vertex wherever the texture has a seam, so anything that moves vertices must move every copy
/// together or the surface tears open.
struct WeldedMesh {
    /// Where each part's vertices start in the global vertex list.
    let partOffsets: [Int]
    /// Global vertex to welded id.
    let weldOf: [Int32]
    /// Welded id to its global vertices (CSR).
    let memberStart: [Int32]
    let members: [Int32]
    /// Welded id to neighboring welded ids (CSR).
    let neighborStart: [Int32]
    let neighbors: [Int32]
    /// Every triangle of every part, as welded ids.
    let triangles: [SIMD3<Int32>]
    /// Which part each triangle belongs to and its triangle number inside that part.
    let trianglePart: [Int32]
    let triangleLocal: [Int32]
    var positions: [SIMD3<Float>]

    var count: Int { positions.count }

    init(_ model: CrispyModel) {
        var offsets: [Int] = []
        var total = 0
        for part in model.parts { offsets.append(total); total += part.positions.count }
        partOffsets = offsets

        let extent = max(simd_reduce_max(model.bounds.size), 1e-4)
        let cell = extent * 1e-6
        var lookup: [SIMD3<Int32>: Int32] = [:]
        lookup.reserveCapacity(total)
        var weld = [Int32](repeating: 0, count: total)
        var welded: [SIMD3<Float>] = []
        welded.reserveCapacity(total)
        var g = 0
        for part in model.parts {
            for p in part.positions {
                let q = p / cell
                let key = SIMD3<Int32>(Int32(clamping: Int(q.x.rounded())), Int32(clamping: Int(q.y.rounded())),
                                       Int32(clamping: Int(q.z.rounded())))
                if let id = lookup[key] {
                    weld[g] = id
                } else {
                    let id = Int32(welded.count)
                    lookup[key] = id
                    welded.append(p)
                    weld[g] = id
                }
                g += 1
            }
        }
        weldOf = weld
        positions = welded
        let n = welded.count

        var counts = [Int32](repeating: 0, count: n + 1)
        for w in weld { counts[Int(w) + 1] += 1 }
        for i in 0..<n { counts[i + 1] += counts[i] }
        memberStart = counts
        var fill = counts
        var list = [Int32](repeating: 0, count: total)
        for (gv, w) in weld.enumerated() {
            list[Int(fill[Int(w)])] = Int32(gv)
            fill[Int(w)] += 1
        }
        members = list

        var tris: [SIMD3<Int32>] = []
        var triPart: [Int32] = []
        var triLocal: [Int32] = []
        var edges: [Int64] = []
        let triangleTotal = model.triangleCount
        tris.reserveCapacity(triangleTotal)
        edges.reserveCapacity(triangleTotal * 6)
        for (pi, part) in model.parts.enumerated() {
            let base = offsets[pi]
            var i = 0
            var local: Int32 = 0
            while i + 2 < part.indices.count {
                let a = weld[base + Int(part.indices[i])]
                let b = weld[base + Int(part.indices[i + 1])]
                let c = weld[base + Int(part.indices[i + 2])]
                tris.append(SIMD3(a, b, c))
                triPart.append(Int32(pi))
                triLocal.append(local)
                for (x, y) in [(a, b), (b, c), (c, a)] where x != y {
                    edges.append(Int64(x) << 32 | Int64(y))
                    edges.append(Int64(y) << 32 | Int64(x))
                }
                local += 1
                i += 3
            }
        }
        triangles = tris
        trianglePart = triPart
        triangleLocal = triLocal
        edges.sort()
        var nStart = [Int32](repeating: 0, count: n + 1)
        var nList: [Int32] = []
        nList.reserveCapacity(edges.count / 2)
        var last: Int64 = -1
        for e in edges where e != last {
            last = e
            let from = Int(e >> 32)
            nStart[from + 1] += 1
            nList.append(Int32(truncatingIfNeeded: e & 0xFFFF_FFFF))
        }
        for i in 0..<n { nStart[i + 1] += nStart[i] }
        neighborStart = nStart
        neighbors = nList
    }

    func neighborRange(_ w: Int) -> Range<Int> { Int(neighborStart[w])..<Int(neighborStart[w + 1]) }
    func memberRange(_ w: Int) -> Range<Int> { Int(memberStart[w])..<Int(memberStart[w + 1]) }

    /// Global vertex number to (part, local index).
    func locate(_ global: Int) -> (part: Int, index: Int) {
        var lo = 0, hi = partOffsets.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if partOffsets[mid] <= global { lo = mid } else { hi = mid - 1 }
        }
        return (lo, global - partOffsets[lo])
    }

    /// Area weighted normals per welded vertex, so seams shade and move as one surface.
    func normals() -> [SIMD3<Float>] {
        var result = [SIMD3<Float>](repeating: .zero, count: count)
        for t in triangles {
            let a = Int(t.x), b = Int(t.y), c = Int(t.z)
            let n = simd_cross(positions[b] - positions[a], positions[c] - positions[a])
            result[a] += n; result[b] += n; result[c] += n
        }
        return result.map { simd_length($0) > 1e-20 ? simd_normalize($0) : SIMD3(0, 1, 0) }
    }

    /// Writes welded positions (and normals, when given) back into the model's parts.
    func write(to model: inout CrispyModel, normals: [SIMD3<Float>]? = nil, only touched: [Int32]? = nil) {
        if let touched {
            for w in touched {
                let p = positions[Int(w)]
                for m in memberRange(Int(w)) {
                    let (part, index) = locate(Int(members[m]))
                    model.parts[part].positions[index] = p
                    if let normals, model.parts[part].hasNormals { model.parts[part].normals[index] = normals[Int(w)] }
                }
            }
            return
        }
        for pi in model.parts.indices {
            let base = partOffsets[pi]
            let hadNormals = model.parts[pi].hasNormals || normals != nil
            var positionsOut = model.parts[pi].positions
            var normalsOut = hadNormals ? (model.parts[pi].hasNormals ? model.parts[pi].normals
                                                                       : Array(repeating: SIMD3(0, 1, 0), count: positionsOut.count)) : []
            for i in positionsOut.indices {
                let w = Int(weldOf[base + i])
                positionsOut[i] = positions[w]
                if let normals, hadNormals { normalsOut[i] = normals[w] }
            }
            model.parts[pi].positions = positionsOut
            if hadNormals { model.parts[pi].normals = normalsOut }
        }
    }

    /// Connected piece number for every triangle, and the triangle count of each piece.
    func components() -> (ofTriangle: [Int32], sizes: [Int]) {
        var parent = Array(0..<Int32(count))
        func find(_ x: Int32) -> Int32 {
            var x = x
            while parent[Int(x)] != x {
                parent[Int(x)] = parent[Int(parent[Int(x)])]
                x = parent[Int(x)]
            }
            return x
        }
        func union(_ a: Int32, _ b: Int32) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[Int(ra)] = rb }
        }
        for t in triangles { union(t.x, t.y); union(t.y, t.z) }
        var label: [Int32: Int32] = [:]
        var sizes: [Int] = []
        var of = [Int32](repeating: 0, count: triangles.count)
        for (i, t) in triangles.enumerated() {
            let root = find(t.x)
            let id: Int32
            if let existing = label[root] {
                id = existing
            } else {
                id = Int32(sizes.count)
                label[root] = id
                sizes.append(0)
            }
            of[i] = id
            sizes[Int(id)] += 1
        }
        return (of, sizes)
    }

    /// Closed loops of edges that only one triangle uses, oriented as the triangles see them. Each loop entry
    /// carries the triangle that owns the edge.
    func boundaryLoops() -> [[(from: Int32, to: Int32, triangle: Int32)]] {
        var counts: [Int64: Int32] = [:]
        counts.reserveCapacity(triangles.count * 3)
        @inline(__always) func key(_ a: Int32, _ b: Int32) -> Int64 {
            let lo = min(a, b), hi = max(a, b)
            return Int64(lo) << 32 | Int64(hi)
        }
        for t in triangles {
            for (a, b) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] where a != b { counts[key(a, b), default: 0] += 1 }
        }
        var next: [Int32: (to: Int32, triangle: Int32)] = [:]
        for (ti, t) in triangles.enumerated() {
            for (a, b) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] where a != b && counts[key(a, b)] == 1 {
                next[a] = (b, Int32(ti))
            }
        }
        var loops: [[(from: Int32, to: Int32, triangle: Int32)]] = []
        var visited = Set<Int32>()
        for start in next.keys.sorted() where !visited.contains(start) {
            var loop: [(from: Int32, to: Int32, triangle: Int32)] = []
            var v = start
            var closed = false
            while let step = next[v], !visited.contains(v) {
                visited.insert(v)
                loop.append((v, step.to, step.triangle))
                v = step.to
                if v == start { closed = true; break }
                if loop.count > 200_000 { break }
            }
            if closed, loop.count >= 3 { loops.append(loop) }
        }
        return loops
    }
}
