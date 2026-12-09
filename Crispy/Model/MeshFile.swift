import Foundation
import simd

/// Saves a scan's edited geometry next to it. Textures are not stored: each part borrows the texture of the
/// original part with the same number when it is loaded again.
enum MeshFile {
    private static let magic: UInt32 = 0x4D53_5243 // "CRSM"
    private static let version: UInt32 = 1

    static func data(for model: CrispyModel) -> Data {
        var d = Data()
        d.appendLE(magic)
        d.appendLE(version)
        d.appendLE(UInt32(model.parts.count))
        for part in model.parts {
            let name = Data(part.name.utf8)
            d.appendLE(UInt32(name.count))
            d.append(name)
            let material = (try? JSONEncoder().encode(part.material)) ?? Data()
            d.appendLE(UInt32(material.count))
            d.append(material)
            var flags: UInt32 = 0
            if part.hasNormals { flags |= 1 }
            if part.hasUVs { flags |= 2 }
            if part.hasColors { flags |= 4 }
            d.appendLE(flags)
            d.appendLE(UInt32(part.positions.count))
            d.appendLE(UInt32(part.indices.count))
            var floats: [Float] = []
            floats.reserveCapacity(part.positions.count * 12)
            for p in part.positions { floats += [p.x, p.y, p.z] }
            if part.hasNormals { for n in part.normals { floats += [n.x, n.y, n.z] } }
            if part.hasUVs { for t in part.uvs { floats += [t.x, t.y] } }
            if part.hasColors { for c in part.colors { floats += [c.x, c.y, c.z, c.w] } }
            floats.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
            part.indices.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        }
        return d
    }

    enum ReadError: Error { case corrupt }

    /// Reads geometry saved by `data(for:)`, taking textures from `original`.
    static func model(from data: Data, original: CrispyModel) throws -> CrispyModel {
        var offset = 0
        func read<T: FixedWidthInteger>(_: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard offset + size <= data.count else { throw ReadError.corrupt }
            var value: T = 0
            _ = withUnsafeMutableBytes(of: &value) { data.copyBytes(to: $0, from: (data.startIndex + offset)..<(data.startIndex + offset + size)) }
            offset += size
            return T(littleEndian: value)
        }
        func bytes(_ count: Int) throws -> Data {
            guard count >= 0, offset + count <= data.count else { throw ReadError.corrupt }
            let out = data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + count))
            offset += count
            return out
        }
        func floats(_ count: Int) throws -> [Float] {
            let raw = try bytes(count * 4)
            var out = [Float](repeating: 0, count: count)
            _ = out.withUnsafeMutableBytes { raw.copyBytes(to: $0) }
            return out
        }
        guard try read(UInt32.self) == magic, try read(UInt32.self) == version else { throw ReadError.corrupt }
        let partCount = Int(try read(UInt32.self))
        guard partCount < 10_000 else { throw ReadError.corrupt }
        var parts: [MeshPart] = []
        for pi in 0..<partCount {
            let name = String(decoding: try bytes(Int(try read(UInt32.self))), as: UTF8.self)
            let materialData = try bytes(Int(try read(UInt32.self)))
            let flags = try read(UInt32.self)
            let vertices = Int(try read(UInt32.self))
            let indexCount = Int(try read(UInt32.self))
            guard vertices < 50_000_000, indexCount < 150_000_000 else { throw ReadError.corrupt }
            let p = try floats(vertices * 3)
            var part = MeshPart(name: name, positions: (0..<vertices).map { SIMD3(p[$0 * 3], p[$0 * 3 + 1], p[$0 * 3 + 2]) },
                                indices: [])
            if flags & 1 != 0 {
                let n = try floats(vertices * 3)
                part.normals = (0..<vertices).map { SIMD3(n[$0 * 3], n[$0 * 3 + 1], n[$0 * 3 + 2]) }
            }
            if flags & 2 != 0 {
                let t = try floats(vertices * 2)
                part.uvs = (0..<vertices).map { SIMD2(t[$0 * 2], t[$0 * 2 + 1]) }
            }
            if flags & 4 != 0 {
                let c = try floats(vertices * 4)
                part.colors = (0..<vertices).map { SIMD4(c[$0 * 4], c[$0 * 4 + 1], c[$0 * 4 + 2], c[$0 * 4 + 3]) }
            }
            let rawIndices = try bytes(indexCount * 4)
            var indices = [UInt32](repeating: 0, count: indexCount)
            _ = indices.withUnsafeMutableBytes { rawIndices.copyBytes(to: $0) }
            guard indices.allSatisfy({ Int($0) < vertices }) else { throw ReadError.corrupt }
            part.indices = indices
            if let material = try? JSONDecoder().decode(SurfaceMaterial.self, from: materialData) { part.material = material }
            if pi < original.parts.count { part.texture = original.parts[pi].texture }
            parts.append(part)
        }
        return CrispyModel(parts: parts)
    }
}
