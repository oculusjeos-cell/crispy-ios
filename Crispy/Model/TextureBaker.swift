import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import simd

/// Bakes paint and finish into a scan's texture, so every export carries the look.
enum TextureBaker {
    private static let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])

    /// Applies paint and finish to one scanned part.
    static func styled(_ part: MeshPart, paint: Paint?, finish: Finish) -> MeshPart {
        var out = part
        out.material.metallic = finish.metallic
        out.material.roughness = finish.roughness
        let tint = paint.map { ColorHex.linear($0.hex) } ?? SIMD4(1, 1, 1, 1)
        switch finish {
        case .chrome:
            out.texture = nil
            out.material.baseColor = paint == nil ? SIMD4(0.96, 0.96, 0.97, 1) : tint
        case .carbon:
            if out.hasUVs {
                out.texture = carbonWeave(tint: paint.map { ColorHex.rgb($0.hex) })
            } else {
                out.material.baseColor = SIMD4(0.05, 0.05, 0.06, 1)
            }
        default:
            if let paint {
                if let texture = part.texture, part.hasUVs {
                    out.texture = painted(texture, hex: paint.hex, detail: paint.detail) ?? texture
                } else {
                    out.material.baseColor = tint
                }
            }
        }
        return out
    }

    /// Repaints a texture: keeps its light and shade (by `detail`) in the new color.
    static func painted(_ image: CGImage, hex: String, detail: Float) -> CGImage? {
        let input = CIImage(cgImage: image)
        let color = ColorHex.rgb(hex)
        let average = averageLuminance(input)
        let k = CGFloat(1 / max(average, 0.05))
        let matrix = CIFilter.colorMatrix()
        matrix.inputImage = input
        func row(_ c: Float) -> CIVector {
            CIVector(x: k * CGFloat(c) * 0.2126, y: k * CGFloat(c) * 0.7152, z: k * CGFloat(c) * 0.0722, w: 0)
        }
        matrix.rVector = row(color.x)
        matrix.gVector = row(color.y)
        matrix.bVector = row(color.z)
        matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        guard let shaded = matrix.outputImage else { return nil }
        let flat = CIImage(color: CIColor(red: CGFloat(color.x), green: CGFloat(color.y), blue: CGFloat(color.z)))
            .cropped(to: input.extent)
        let mix = CIFilter.dissolveTransition()
        mix.inputImage = flat
        mix.targetImage = shaded
        mix.time = min(max(detail, 0), 1)
        guard let output = mix.outputImage?.cropped(to: input.extent) else { return nil }
        return context.createCGImage(output, from: input.extent, format: .RGBA8,
                                     colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    static func averageLuminance(_ image: CIImage) -> Float {
        let filter = CIFilter.areaAverage()
        filter.inputImage = image
        filter.extent = image.extent
        guard let output = filter.outputImage else { return 0.5 }
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(output, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return (0.2126 * Float(pixel[0]) + 0.7152 * Float(pixel[1]) + 0.0722 * Float(pixel[2])) / 255
    }

    /// A 2x2 twill carbon fiber pattern, optionally tinted.
    static func carbonWeave(tint: SIMD3<Float>?, size: Int = 1024, tiles: Int = 48) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let t = tint ?? SIMD3(0.16, 0.16, 0.18)
        let cell = CGFloat(size) / CGFloat(tiles)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        func shade(_ f: Float) -> CGColor {
            CGColor(colorSpace: space, components: [CGFloat(t.x * f), CGFloat(t.y * f), CGFloat(t.z * f), 1])!
        }
        for row in 0..<tiles {
            for col in 0..<tiles {
                let rect = CGRect(x: CGFloat(col) * cell, y: CGFloat(row) * cell, width: cell, height: cell)
                let horizontal = (row + col) % 4 < 2
                let colors = horizontal ? [shade(0.35), shade(1.0), shade(0.35)] : [shade(0.2), shade(0.6), shade(0.2)]
                guard let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, 0.5, 1]) else { continue }
                ctx.saveGState()
                ctx.clip(to: rect.insetBy(dx: 0.5, dy: 0.5))
                let start = horizontal ? CGPoint(x: rect.minX, y: rect.midY) : CGPoint(x: rect.midX, y: rect.minY)
                let end = horizontal ? CGPoint(x: rect.maxX, y: rect.midY) : CGPoint(x: rect.midX, y: rect.maxY)
                ctx.drawLinearGradient(gradient, start: start, end: end, options: [])
                ctx.restoreGState()
            }
        }
        return ctx.makeImage()
    }
}
