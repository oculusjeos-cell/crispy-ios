import CoreGraphics
import Foundation
import simd

/// A small procedural coupe so the editor and exports can be tried before the first scan. Nose faces +Z.
enum SampleModels {
    static func coupe() -> CrispyModel {
        var body = MeshPart(name: "body", positions: [], indices: [])
        // Lower body, hood line and cabin, in meters (about the size of a compact coupe).
        addBox(&body, min: SIMD3(-0.9, 0.28, -2.2), max: SIMD3(0.9, 0.82, 2.2))
        addTaperedBox(&body, bottomMin: SIMD3(-0.82, 0.82, -1.25), bottomMax: SIMD3(0.82, 0.82, 0.75),
                      topMin: SIMD3(-0.7, 1.32, -0.95), topMax: SIMD3(0.7, 1.32, 0.15))
        body.texture = paintTexture()
        body.material = SurfaceMaterial(baseColor: SIMD4(1, 1, 1, 1), metallic: 0, roughness: 0.35)
        body.recomputeNormals()

        var wheels = MeshPart(name: "wheels", positions: [], indices: [])
        for x: Float in [-0.9, 0.9] {
            for z: Float in [-1.4, 1.35] { addWheel(&wheels, center: SIMD3(x, 0.33, z), radius: 0.33, width: 0.24) }
        }
        wheels.material = SurfaceMaterial(baseColor: SIMD4(0.02, 0.02, 0.025, 1), metallic: 0, roughness: 0.8, doubleSided: true)
        wheels.recomputeNormals()
        return CrispyModel(parts: [body, wheels])
    }

    static func addBox(_ part: inout MeshPart, min a: SIMD3<Float>, max b: SIMD3<Float>) {
        addTaperedBox(&part, bottomMin: a, bottomMax: SIMD3(b.x, a.y, b.z), topMin: SIMD3(a.x, b.y, a.z), topMax: b)
    }

    /// A box whose top face can be smaller than its bottom. Each face gets its own vertices and full UVs.
    static func addTaperedBox(_ part: inout MeshPart, bottomMin: SIMD3<Float>, bottomMax: SIMD3<Float>,
                              topMin: SIMD3<Float>, topMax: SIMD3<Float>) {
        let b0 = SIMD3(bottomMin.x, bottomMin.y, bottomMin.z), b1 = SIMD3(bottomMax.x, bottomMin.y, bottomMin.z)
        let b2 = SIMD3(bottomMax.x, bottomMin.y, bottomMax.z), b3 = SIMD3(bottomMin.x, bottomMin.y, bottomMax.z)
        let t0 = SIMD3(topMin.x, topMin.y, topMin.z), t1 = SIMD3(topMax.x, topMin.y, topMin.z)
        let t2 = SIMD3(topMax.x, topMin.y, topMax.z), t3 = SIMD3(topMin.x, topMin.y, topMax.z)
        // Counter-clockwise when seen from outside.
        let faces: [[SIMD3<Float>]] = [
            [b3, b2, t2, t3], // front (+Z)
            [b1, b0, t0, t1], // back
            [b2, b1, t1, t2], // right (+X)
            [b0, b3, t3, t0], // left
            [t3, t2, t1, t0], // top
            [b0, b1, b2, b3], // bottom
        ]
        for face in faces {
            let base = UInt32(part.positions.count)
            part.positions += face
            part.uvs += [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)]
            part.indices += [base, base + 1, base + 2, base, base + 2, base + 3]
        }
    }

    static func addWheel(_ part: inout MeshPart, center: SIMD3<Float>, radius: Float, width: Float, segments: Int = 28) {
        let side: Float = center.x < 0 ? -1 : 1
        let inner = center.x - side * width / 2, outer = center.x + side * width / 2
        let base = UInt32(part.positions.count)
        for i in 0..<segments {
            let a = Float(i) / Float(segments) * 2 * .pi
            let y = center.y + radius * sin(a), z = center.z + radius * cos(a)
            part.positions += [SIMD3(inner, y, z), SIMD3(outer, y, z)]
        }
        let capCenter = UInt32(part.positions.count)
        part.positions.append(SIMD3(outer, center.y, center.z))
        for i in 0..<segments {
            let j = (i + 1) % segments
            let a0 = base + UInt32(i * 2), a1 = a0 + 1
            let b0 = base + UInt32(j * 2), b1 = b0 + 1
            if side > 0 {
                part.indices += [a0, b0, b1, a0, b1, a1, capCenter, a1, b1]
            } else {
                part.indices += [a0, b1, b0, a0, a1, b1, capCenter, b1, a1]
            }
        }
    }

    /// Red paint with a soft top light and a white racing stripe down the middle.
    static func paintTexture(size: Int = 512) -> CGImage? {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let colors = [CGColor(colorSpace: space, components: [0.55, 0.04, 0.05, 1])!,
                      CGColor(colorSpace: space, components: [0.86, 0.1, 0.1, 1])!]
        if let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size), options: [])
        }
        ctx.setFillColor(CGColor(colorSpace: space, components: [0.96, 0.96, 0.96, 1])!)
        let s = CGFloat(size)
        ctx.fill(CGRect(x: s * 0.4, y: 0, width: s * 0.08, height: s))
        ctx.fill(CGRect(x: s * 0.52, y: 0, width: s * 0.08, height: s))
        return ctx.makeImage()
    }
}
