import CoreGraphics
import Foundation
import simd

/// Where an edited model sits relative to the scan it came from: rotate about Y, move so it stands centered on
/// the ground, then scale.
struct EditFrame: Equatable {
    var rotation: simd_quatf
    var offset: SIMD3<Float>
    var scale: Float
    /// Per axis stretch after rotation, about the ground center.
    var stretch = SIMD3<Float>(1, 1, 1)

    static let identity = EditFrame(rotation: simd_quatf(angle: 0, axis: SIMD3(0, 1, 0)), offset: .zero, scale: 1)

    private var axisScale: SIMD3<Float> { scale * stretch }

    func apply(_ p: SIMD3<Float>) -> SIMD3<Float> { axisScale * (rotation.act(p) + offset) }
    func applyNormal(_ n: SIMD3<Float>) -> SIMD3<Float> {
        let v = rotation.act(n) / stretch
        return simd_length(v) > 1e-12 ? simd_normalize(v) : n
    }
    func invert(_ q: SIMD3<Float>) -> SIMD3<Float> { rotation.inverse.act(q / axisScale - offset) }
    /// A direction or movement in the edited frame, taken back to the scan's frame.
    func invertVector(_ v: SIMD3<Float>) -> SIMD3<Float> { rotation.inverse.act(v / axisScale) }
    func invertNormal(_ n: SIMD3<Float>) -> SIMD3<Float> {
        let v = rotation.inverse.act(n * stretch)
        return simd_length(v) > 1e-12 ? simd_normalize(v) : n
    }
    /// How much a length on the scan grows in the edited frame, on average.
    var meanScale: Float { scale * (stretch.x + stretch.y + stretch.z) / 3 }
}

enum MeshOps {
    static func rotationY(degrees: Float) -> simd_quatf {
        simd_quatf(angle: degrees * .pi / 180, axis: SIMD3(0, 1, 0))
    }

    /// Moves a raw scan so its footprint is centered on the origin and its lowest point is at y = 0.
    static func grounded(_ model: CrispyModel) -> CrispyModel {
        let b = model.bounds
        let shift = SIMD3<Float>(-b.center.x, -b.min.y, -b.center.z)
        var out = model
        for i in out.parts.indices { out.parts[i].positions = out.parts[i].positions.map { $0 + shift } }
        return out
    }

    static func transformed(_ part: MeshPart, by frame: EditFrame) -> MeshPart {
        var out = part
        out.positions = part.positions.map(frame.apply)
        if part.hasNormals { out.normals = part.normals.map(frame.applyNormal) }
        return out
    }

    /// Keeps triangles whose centroid lies inside `box`. Unused vertices are removed.
    static func cropped(_ part: MeshPart, to box: Bounds) -> MeshPart {
        var keep: [UInt32] = []
        keep.reserveCapacity(part.indices.count)
        var i = 0
        while i + 2 < part.indices.count {
            let a = part.indices[i], b = part.indices[i + 1], c = part.indices[i + 2]
            let centroid = (part.positions[Int(a)] + part.positions[Int(b)] + part.positions[Int(c)]) / 3
            if all(centroid .>= box.min) && all(centroid .<= box.max) { keep += [a, b, c] }
            i += 3
        }
        return compacted(part, indices: keep)
    }

    /// Rebuilds a part with only the vertices that `indices` use.
    static func compacted(_ part: MeshPart, indices: [UInt32]) -> MeshPart {
        var remap = [Int32](repeating: -1, count: part.positions.count)
        var out = part
        out.positions = []; out.normals = []; out.uvs = []; out.colors = []; out.indices = []
        out.indices.reserveCapacity(indices.count)
        for index in indices {
            let old = Int(index)
            if remap[old] < 0 {
                remap[old] = Int32(out.positions.count)
                out.positions.append(part.positions[old])
                if part.hasNormals { out.normals.append(part.normals[old]) }
                if part.hasUVs { out.uvs.append(part.uvs[old]) }
                if part.hasColors { out.colors.append(part.colors[old]) }
            }
            out.indices.append(UInt32(remap[old]))
        }
        return out
    }

    /// Edit frame and crop result for a scan. The crop box is given as fractions of the rotated scan's bounds.
    static func frame(for base: CrispyModel, yawDegrees: Float, crop: CropBox, scale: Float)
        -> (frame: EditFrame, parts: [MeshPart]) {
        frame(for: base, rotation: rotationY(degrees: yawDegrees), stretch: SIMD3(1, 1, 1), crop: crop, scale: scale)
    }

    static func frame(for base: CrispyModel, rotation: simd_quatf, stretch: SIMD3<Float>, crop: CropBox, scale: Float,
                      fixedOffset: SIMD3<Float>? = nil) -> (frame: EditFrame, parts: [MeshPart]) {
        let rotatedFrame = EditFrame(rotation: rotation, offset: .zero, scale: 1)
        var rotatedParts = base.parts.map { transformed($0, by: rotatedFrame) }
        let rb = CrispyModel(parts: rotatedParts).bounds
        if !crop.isFull {
            let box = Bounds(min: rb.min + crop.lower * rb.size - 1e-5, max: rb.min + crop.upper * rb.size + 1e-5)
            rotatedParts = rotatedParts.map { cropped($0, to: box) }
        }
        let cb = CrispyModel(parts: rotatedParts).bounds
        let offset = fixedOffset ?? SIMD3<Float>(-cb.center.x, -cb.min.y, -cb.center.z)
        let frame = EditFrame(rotation: rotation, offset: offset, scale: scale, stretch: stretch)
        let axisScale = scale * stretch
        let stretched = stretch != SIMD3(1, 1, 1)
        let finalParts = rotatedParts.map { part -> MeshPart in
            var p = part
            p.positions = part.positions.map { axisScale * ($0 + offset) }
            if stretched, part.hasNormals {
                p.normals = part.normals.map { n in
                    let v = n / stretch
                    return simd_length(v) > 1e-12 ? simd_normalize(v) : n
                }
            }
            return p
        }
        return (frame, finalParts)
    }

    // MARK: Low poly

    /// One vertex colored mesh with at most `targetTriangles` triangles, made by vertex clustering. Colors come
    /// from each part's texture, vertex colors or base color.
    static func lowPoly(_ model: CrispyModel, targetTriangles: Int) -> MeshPart {
        var merged = MeshPart(name: "body", positions: [], indices: [])
        for part in model.parts where !part.positions.isEmpty {
            let base = UInt32(merged.positions.count)
            let sampler = part.hasUVs ? part.texture.flatMap(TextureSampler.init) : nil
            for v in part.positions.indices {
                var color = part.material.baseColor
                if part.hasColors { color *= part.colors[v] }
                if let sampler { color *= sampler.linearColor(at: part.uvs[v]) }
                merged.colors.append(color)
            }
            merged.positions += part.positions
            merged.indices += part.indices.map { $0 + base }
        }
        guard merged.triangleCount > targetTriangles, merged.triangleCount > 0 else {
            merged.recomputeNormals()
            merged.material = SurfaceMaterial(baseColor: SIMD4(1, 1, 1, 1), metallic: 0, roughness: 0.5)
            return merged
        }
        let bounds = CrispyModel(parts: [merged]).bounds
        var low = 2, high = 512
        var best = cluster(merged, bounds: bounds, resolution: low)
        while low <= high {
            let mid = (low + high) / 2
            let candidate = cluster(merged, bounds: bounds, resolution: mid)
            if candidate.triangleCount <= targetTriangles {
                best = candidate
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        best.recomputeNormals()
        best.material = SurfaceMaterial(baseColor: SIMD4(1, 1, 1, 1), metallic: 0, roughness: 0.5)
        return best
    }

    static func cluster(_ part: MeshPart, bounds: Bounds, resolution: Int) -> MeshPart {
        let extent = max(bounds.size.x, bounds.size.y, bounds.size.z, 1e-6)
        let cell = extent / Float(resolution)
        var clusterOf = [Int32](repeating: 0, count: part.positions.count)
        var keys: [Int64: Int32] = [:]
        var sums: [SIMD3<Float>] = []
        var colorSums: [SIMD4<Float>] = []
        var counts: [Float] = []
        for (v, p) in part.positions.enumerated() {
            let q = (p - bounds.min) / cell
            let key = (Int64(max(0, q.x)) << 42) | (Int64(max(0, q.y)) << 21) | Int64(max(0, q.z))
            let id: Int32
            if let existing = keys[key] {
                id = existing
            } else {
                id = Int32(sums.count)
                keys[key] = id
                sums.append(.zero); colorSums.append(.zero); counts.append(0)
            }
            clusterOf[v] = id
            sums[Int(id)] += p
            colorSums[Int(id)] += part.hasColors ? part.colors[v] : SIMD4(1, 1, 1, 1)
            counts[Int(id)] += 1
        }
        var out = MeshPart(name: part.name, positions: [], indices: [])
        out.positions = zip(sums, counts).map { $0 / $1 }
        out.colors = zip(colorSums, counts).map { $0 / $1 }
        var seen = Set<SIMD3<UInt32>>()
        var i = 0
        while i + 2 < part.indices.count {
            let a = UInt32(clusterOf[Int(part.indices[i])])
            let b = UInt32(clusterOf[Int(part.indices[i + 1])])
            let c = UInt32(clusterOf[Int(part.indices[i + 2])])
            i += 3
            if a == b || b == c || a == c { continue }
            let sorted = [a, b, c].sorted()
            if seen.insert(SIMD3(sorted[0], sorted[1], sorted[2])).inserted { out.indices += [a, b, c] }
        }
        return compacted(out, indices: out.indices)
    }
}

/// Crop limits as fractions (0...1) of the model's bounds on each axis.
struct CropBox: Codable, Equatable {
    var lower = SIMD3<Float>(0, 0, 0)
    var upper = SIMD3<Float>(1, 1, 1)

    var isFull: Bool { lower == .zero && upper == SIMD3(1, 1, 1) }
}

/// Reads colors out of a CGImage. UVs use the USD convention (v = 0 at the bottom).
struct TextureSampler {
    let width: Int
    let height: Int
    private let pixels: [UInt8]

    init?(_ image: CGImage) {
        let width = image.width, height = image.height
        self.width = width
        self.height = height
        guard width > 0, height > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        pixels = buffer
    }

    /// sRGB encoded color, 0...1.
    func color(at uv: SIMD2<Float>) -> SIMD4<Float> {
        let u = uv.x - floor(uv.x), v = uv.y - floor(uv.y)
        let x = min(width - 1, max(0, Int(u * Float(width))))
        let y = min(height - 1, max(0, Int((1 - v) * Float(height))))
        let o = (y * width + x) * 4
        return SIMD4(Float(pixels[o]), Float(pixels[o + 1]), Float(pixels[o + 2]), Float(pixels[o + 3])) / 255
    }

    func linearColor(at uv: SIMD2<Float>) -> SIMD4<Float> {
        let c = color(at: uv)
        return SIMD4(Self.toLinear(c.x), Self.toLinear(c.y), Self.toLinear(c.z), c.w)
    }

    static func toLinear(_ c: Float) -> Float { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
}
