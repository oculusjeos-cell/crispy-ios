import CoreGraphics
import Foundation
import simd

/// Writes binary glTF 2.0 (.glb). Texture V is flipped to glTF's top-left origin.
enum GLBWriter {
    static func data(for model: CrispyModel) throws -> Data {
        var bin = Data()
        var bufferViews: [[String: Any]] = []
        var accessors: [[String: Any]] = []
        var images: [[String: Any]] = []
        var textures: [[String: Any]] = []
        var materials: [[String: Any]] = []
        var primitives: [[String: Any]] = []

        func align() { while bin.count % 4 != 0 { bin.append(0) } }

        func addView(_ data: Data, target: Int?) -> Int {
            align()
            var view: [String: Any] = ["buffer": 0, "byteOffset": bin.count, "byteLength": data.count]
            if let target { view["target"] = target }
            bin.append(data)
            bufferViews.append(view)
            return bufferViews.count - 1
        }

        func addAccessor(view: Int, componentType: Int, count: Int, type: String,
                         min: [Float]? = nil, max: [Float]? = nil, normalized: Bool = false) -> Int {
            var a: [String: Any] = ["bufferView": view, "componentType": componentType, "count": count, "type": type]
            if let min { a["min"] = min.map { Double($0) } }
            if let max { a["max"] = max.map { Double($0) } }
            if normalized { a["normalized"] = true }
            accessors.append(a)
            return accessors.count - 1
        }

        for part in model.parts where part.triangleCount > 0 {
            var attributes: [String: Int] = [:]
            var pos = Data(capacity: part.positions.count * 12)
            var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
            for p in part.positions {
                pos.appendLE(p.x); pos.appendLE(p.y); pos.appendLE(p.z)
                lo = simd_min(lo, p); hi = simd_max(hi, p)
            }
            attributes["POSITION"] = addAccessor(view: addView(pos, target: 34962), componentType: 5126,
                                                 count: part.positions.count, type: "VEC3",
                                                 min: [lo.x, lo.y, lo.z], max: [hi.x, hi.y, hi.z])
            if part.hasNormals {
                var d = Data(capacity: part.normals.count * 12)
                for n in part.normals { d.appendLE(n.x); d.appendLE(n.y); d.appendLE(n.z) }
                attributes["NORMAL"] = addAccessor(view: addView(d, target: 34962), componentType: 5126,
                                                   count: part.normals.count, type: "VEC3")
            }
            var textureIndex: Int?
            if part.hasUVs, let texture = part.texture, let png = ImageCoding.png(texture) {
                var d = Data(capacity: part.uvs.count * 8)
                for uv in part.uvs { d.appendLE(uv.x); d.appendLE(1 - uv.y) }
                attributes["TEXCOORD_0"] = addAccessor(view: addView(d, target: 34962), componentType: 5126,
                                                       count: part.uvs.count, type: "VEC2")
                images.append(["bufferView": addView(png, target: nil), "mimeType": "image/png"])
                textures.append(["source": images.count - 1, "sampler": 0])
                textureIndex = textures.count - 1
            }
            if part.hasColors {
                var d = Data(capacity: part.colors.count * 16)
                for c in part.colors { d.appendLE(c.x); d.appendLE(c.y); d.appendLE(c.z); d.appendLE(c.w) }
                attributes["COLOR_0"] = addAccessor(view: addView(d, target: 34962), componentType: 5126,
                                                    count: part.colors.count, type: "VEC4")
            }
            var idx = Data(capacity: part.indices.count * 4)
            for i in part.indices { idx.appendLE(i) }
            let indices = addAccessor(view: addView(idx, target: 34963), componentType: 5125,
                                      count: part.indices.count, type: "SCALAR")

            let m = part.material
            var pbr: [String: Any] = [
                "baseColorFactor": [m.baseColor.x, m.baseColor.y, m.baseColor.z, m.baseColor.w].map { Double($0) },
                "metallicFactor": Double(m.metallic),
                "roughnessFactor": Double(m.roughness),
            ]
            if let textureIndex { pbr["baseColorTexture"] = ["index": textureIndex] }
            var material: [String: Any] = ["name": part.name, "pbrMetallicRoughness": pbr, "doubleSided": m.doubleSided]
            if m.usesAlpha { material["alphaMode"] = "BLEND" }
            materials.append(material)
            primitives.append(["attributes": attributes, "indices": indices, "material": materials.count - 1, "mode": 4])
        }
        align()

        var json: [String: Any] = [
            "asset": ["version": "2.0", "generator": "Crispy"],
            "scene": 0,
            "scenes": [["nodes": [0]]],
            "nodes": [["name": "Crispy", "mesh": 0]],
            "meshes": [["name": "Crispy", "primitives": primitives]],
            "buffers": [["byteLength": bin.count]],
            "bufferViews": bufferViews,
            "accessors": accessors,
            "materials": materials,
        ]
        if !images.isEmpty {
            json["images"] = images
            json["textures"] = textures
            json["samplers"] = [["magFilter": 9729, "minFilter": 9987, "wrapS": 10497, "wrapT": 10497]]
        }
        var jsonData = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        while jsonData.count % 4 != 0 { jsonData.append(0x20) }

        var out = Data()
        out.appendLE(UInt32(0x46546C67)) // glTF
        out.appendLE(UInt32(2))
        out.appendLE(UInt32(12 + 8 + jsonData.count + 8 + bin.count))
        out.appendLE(UInt32(jsonData.count))
        out.appendLE(UInt32(0x4E4F534A)) // JSON
        out.append(jsonData)
        out.appendLE(UInt32(bin.count))
        out.appendLE(UInt32(0x004E4942)) // BIN
        out.append(bin)
        return out
    }
}

/// Binary STL in millimeters, the unit slicers expect.
enum STLWriter {
    static func data(for model: CrispyModel) -> Data {
        let count = model.triangleCount
        var out = Data(count: 80)
        let header = Data("Crispy STL (millimeters)".utf8)
        out.replaceSubrange(0..<header.count, with: header)
        out.appendLE(UInt32(count))
        for part in model.parts {
            var i = 0
            while i + 2 < part.indices.count {
                let a = part.positions[Int(part.indices[i])] * 1000
                let b = part.positions[Int(part.indices[i + 1])] * 1000
                let c = part.positions[Int(part.indices[i + 2])] * 1000
                var n = simd_cross(b - a, c - a)
                n = simd_length(n) > 0 ? simd_normalize(n) : .zero
                for v in [n, a, b, c] { out.appendLE(v.x); out.appendLE(v.y); out.appendLE(v.z) }
                out.appendLE(UInt16(0))
                i += 3
            }
        }
        return out
    }
}
