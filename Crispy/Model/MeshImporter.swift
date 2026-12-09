import CoreGraphics
import Foundation
import ModelIO
import simd

enum MeshImportError: LocalizedError {
    case unreadable
    case empty

    var errorDescription: String? {
        switch self {
        case .unreadable: "The model file couldn't be read."
        case .empty: "The model has no surfaces."
        }
    }
}

/// Reads a USDZ (from Object Capture or from Crispy) into a CrispyModel.
enum MeshImporter {
    static func load(usdz url: URL) throws -> CrispyModel {
        guard MDLAsset.canImportFileExtension(url.pathExtension) else { throw MeshImportError.unreadable }
        let asset = MDLAsset(url: url)
        var meshes: [(MDLMesh, simd_float4x4)] = []
        for i in 0..<asset.count {
            collect(asset.object(at: i), into: &meshes)
        }
        let archive = (try? Data(contentsOf: url)).map(ZipReader.entries) ?? [:]
        let texture = baseColorTexture(in: archive)

        var parts: [MeshPart] = []
        for (mesh, transform) in meshes {
            let positions = attribute3(mesh, MDLVertexAttributePosition).map { p -> SIMD3<Float> in
                let h = transform * SIMD4(p, 1)
                return SIMD3(h.x, h.y, h.z)
            }
            guard !positions.isEmpty else { continue }
            let normalMatrix = simd_float3x3(SIMD3(transform.columns.0.x, transform.columns.0.y, transform.columns.0.z),
                                             SIMD3(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z),
                                             SIMD3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z))
            let normals = attribute3(mesh, MDLVertexAttributeNormal).map { n -> SIMD3<Float> in
                let t = normalMatrix * n
                return simd_length(t) > 0 ? simd_normalize(t) : t
            }
            let uvs = attribute2(mesh, MDLVertexAttributeTextureCoordinate)
            var indices: [UInt32] = []
            for case let submesh as MDLSubmesh in mesh.submeshes ?? [] where submesh.geometryType == .triangles {
                let buffer = submesh.indexBuffer(asIndexType: .uInt32)
                let map = buffer.map()
                let pointer = map.bytes.bindMemory(to: UInt32.self, capacity: submesh.indexCount)
                indices += UnsafeBufferPointer(start: pointer, count: submesh.indexCount)
            }
            guard !indices.isEmpty else { continue }
            var part = MeshPart(name: mesh.name.isEmpty ? "scan" : mesh.name, positions: positions, indices: indices)
            if normals.count == positions.count { part.normals = normals } else { part.recomputeNormals() }
            if uvs.count == positions.count, texture != nil {
                part.uvs = uvs
                part.texture = texture
            }
            part.material = SurfaceMaterial(baseColor: SIMD4(1, 1, 1, 1), metallic: 0, roughness: 0.7)
            parts.append(part)
        }
        guard !parts.isEmpty else { throw MeshImportError.empty }
        return CrispyModel(parts: parts)
    }

    private static func collect(_ object: MDLObject, into meshes: inout [(MDLMesh, simd_float4x4)]) {
        if let mesh = object as? MDLMesh {
            meshes.append((mesh, MDLTransform.globalTransform(with: object, atTime: 0)))
        }
        for child in object.children.objects { collect(child, into: &meshes) }
    }

    private static func attribute3(_ mesh: MDLMesh, _ name: String) -> [SIMD3<Float>] {
        guard let data = mesh.vertexAttributeData(forAttributeNamed: name, as: .float3) else { return [] }
        let count = mesh.vertexCount
        var out = [SIMD3<Float>](); out.reserveCapacity(count)
        for i in 0..<count {
            let p = data.dataStart.advanced(by: i * data.stride).assumingMemoryBound(to: Float.self)
            out.append(SIMD3(p[0], p[1], p[2]))
        }
        return out
    }

    private static func attribute2(_ mesh: MDLMesh, _ name: String) -> [SIMD2<Float>] {
        guard let data = mesh.vertexAttributeData(forAttributeNamed: name, as: .float2) else { return [] }
        let count = mesh.vertexCount
        var out = [SIMD2<Float>](); out.reserveCapacity(count)
        for i in 0..<count {
            let p = data.dataStart.advanced(by: i * data.stride).assumingMemoryBound(to: Float.self)
            out.append(SIMD2(p[0], p[1]))
        }
        return out
    }

    /// Object Capture names its color texture "..._tex0.png" next to normal ("norm") and occlusion ("ao") maps.
    static func baseColorTexture(in archive: [String: Data]) -> CGImage? {
        let images = archive.filter { ["png", "jpg", "jpeg"].contains(($0.key as NSString).pathExtension.lowercased()) }
        func score(_ name: String) -> Int {
            let n = (name as NSString).lastPathComponent.lowercased()
            if n.contains("norm") || n.contains("_ao") || n.contains("rough") || n.contains("metal") || n.contains("occlusion") { return -1 }
            if n.contains("tex0") || n.contains("diffuse") || n.contains("albedo") || n.contains("basecolor") || n.contains("base_color") { return 2 }
            return 1
        }
        let best = images.filter { score($0.key) >= 0 }
            .max { (score($0.key), $0.value.count) < (score($1.key), $1.value.count) }
        return best.flatMap { ImageCoding.image(from: $0.value) }
    }
}
