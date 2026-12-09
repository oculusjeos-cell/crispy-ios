import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ImageCoding {
    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    static func image(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

/// Writes a model as a USDZ (USDA root layer plus PNG textures) that AR Quick Look can open.
enum USDZWriter {
    static func data(for model: CrispyModel) -> Data {
        var zip = ZipWriter()
        var textures: [(String, Data)] = []
        var usda = """
        #usda 1.0
        (
            defaultPrim = "Crispy"
            metersPerUnit = 1
            upAxis = "Y"
        )

        def Xform "Crispy" (
            kind = "component"
        )
        {

        """
        var materials = ""
        for (index, part) in model.parts.enumerated() where part.triangleCount > 0 {
            let name = "part\(index)"
            var texturePath: String?
            if part.hasUVs, let texture = part.texture, let png = ImageCoding.png(texture) {
                texturePath = "textures/\(name).png"
                textures.append((texturePath!, png))
            }
            usda += mesh(part, name: name)
            materials += material(part, name: name, texturePath: texturePath)
        }
        usda += "    def Scope \"Materials\"\n    {\n" + materials + "    }\n}\n"
        zip.add(name: "model.usda", contents: Data(usda.utf8))
        for (path, png) in textures { zip.add(name: path, contents: png) }
        return zip.finished()
    }

    private static func f(_ v: Float) -> String {
        if v == v.rounded() && abs(v) < 1e6 { return String(Int(v)) }
        return String(format: "%.6g", v)
    }

    private static func mesh(_ part: MeshPart, name: String) -> String {
        var s = "    def Mesh \"\(name)\"\n    {\n"
        s += "        uniform bool doubleSided = \(part.material.doubleSided ? 1 : 0)\n"
        s += "        int[] faceVertexCounts = [" + Array(repeating: "3", count: part.triangleCount).joined(separator: ",") + "]\n"
        s += "        int[] faceVertexIndices = [" + part.indices.map { String($0) }.joined(separator: ",") + "]\n"
        s += "        point3f[] points = [" + part.positions.map { "(\(f($0.x)),\(f($0.y)),\(f($0.z)))" }.joined(separator: ",") + "]\n"
        if part.hasNormals {
            s += "        normal3f[] normals = [" + part.normals.map { "(\(f($0.x)),\(f($0.y)),\(f($0.z)))" }.joined(separator: ",") + "] (\n            interpolation = \"vertex\"\n        )\n"
        }
        if part.hasUVs {
            s += "        texCoord2f[] primvars:st = [" + part.uvs.map { "(\(f($0.x)),\(f($0.y)))" }.joined(separator: ",") + "] (\n            interpolation = \"vertex\"\n        )\n"
        }
        if part.hasColors {
            s += "        color3f[] primvars:displayColor = [" + part.colors.map { "(\(f($0.x)),\(f($0.y)),\(f($0.z)))" }.joined(separator: ",") + "] (\n            interpolation = \"vertex\"\n        )\n"
        }
        s += "        uniform token subdivisionScheme = \"none\"\n"
        s += "        rel material:binding = </Crispy/Materials/\(name)Material>\n"
        s += "    }\n\n"
        return s
    }

    private static func material(_ part: MeshPart, name: String, texturePath: String?) -> String {
        let m = part.material
        let path = "/Crispy/Materials/\(name)Material"
        var s = "        def Material \"\(name)Material\"\n        {\n"
        s += "            token outputs:surface.connect = <\(path)/Surface.outputs:surface>\n"
        s += "            def Shader \"Surface\"\n            {\n"
        s += "                uniform token info:id = \"UsdPreviewSurface\"\n"
        if texturePath != nil {
            s += "                color3f inputs:diffuseColor.connect = <\(path)/Texture.outputs:rgb>\n"
            if m.usesAlpha {
                s += "                float inputs:opacity.connect = <\(path)/Texture.outputs:a>\n"
                s += "                float inputs:opacityThreshold = 0.1\n"
            }
        } else if part.hasColors {
            s += "                color3f inputs:diffuseColor.connect = <\(path)/Color.outputs:result>\n"
        } else {
            s += "                color3f inputs:diffuseColor = (\(f(m.baseColor.x)),\(f(m.baseColor.y)),\(f(m.baseColor.z)))\n"
        }
        s += "                float inputs:metallic = \(f(m.metallic))\n"
        s += "                float inputs:roughness = \(f(m.roughness))\n"
        s += "                token outputs:surface\n"
        s += "            }\n"
        if let texturePath {
            s += """
                        def Shader "Texture"
                        {
                            uniform token info:id = "UsdUVTexture"
                            asset inputs:file = @\(texturePath)@
                            float2 inputs:st.connect = <\(path)/TexCoords.outputs:result>
                            token inputs:wrapS = "repeat"
                            token inputs:wrapT = "repeat"
                            token inputs:sourceColorSpace = "sRGB"
                            float3 outputs:rgb
                            float outputs:a
                        }
                        def Shader "TexCoords"
                        {
                            uniform token info:id = "UsdPrimvarReader_float2"
                            string inputs:varname = "st"
                            float2 outputs:result
                        }

            """
        } else if part.hasColors {
            s += """
                        def Shader "Color"
                        {
                            uniform token info:id = "UsdPrimvarReader_float3"
                            string inputs:varname = "displayColor"
                            float3 outputs:result
                        }

            """
        }
        s += "        }\n"
        return s
    }
}
