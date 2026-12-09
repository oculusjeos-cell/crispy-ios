import CoreGraphics
import Foundation
import simd
import SwiftUI
import UIKit

enum Finish: String, Codable, CaseIterable, Identifiable {
    case original, matte, satin, gloss, chrome, carbon

    var id: String { rawValue }
    var title: String {
        switch self {
        case .original: "Original"
        case .matte: "Matte"
        case .satin: "Satin"
        case .gloss: "Gloss"
        case .chrome: "Chrome"
        case .carbon: "Carbon"
        }
    }

    var roughness: Float {
        switch self {
        case .original: 0.7
        case .matte: 0.95
        case .satin: 0.5
        case .gloss: 0.16
        case .chrome: 0.06
        case .carbon: 0.3
        }
    }

    var metallic: Float { self == .chrome ? 1 : 0 }
}

struct Paint: Codable, Equatable {
    /// sRGB hex such as "#1E5BFF".
    var hex: String
    /// 0 is a flat color, 1 keeps all of the scan's shading.
    var detail: Float = 0.75
}

struct LabelItem: Codable, Equatable, Identifiable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case text, sticker
        var id: String { rawValue }
    }

    var id = UUID()
    var kind: Kind
    var text: String
    var hex: String = "#FFFFFF"
    /// Point on the scan in its original (unedited) frame.
    var position: SIMD3<Float>
    var normal: SIMD3<Float>
    /// Height in meters before the model's scale.
    var size: Float
}

struct ScanEdits: Codable, Equatable {
    var paint: Paint?
    var finish: Finish = .original
    var scale: Float = 1
    var yawDegrees: Float = 0
    /// Extra rotation applied before the yaw, as a quaternion (ix, iy, iz, r). Levels a crooked scan.
    var tilt = SIMD4<Float>(0, 0, 0, 1)
    /// Per axis stretch in the edited frame (x wide, y tall, z long).
    var stretch = SIMD3<Float>(1, 1, 1)
    var crop = CropBox()
    var labels: [LabelItem] = []
    /// Bumped whenever the scan's geometry is edited (sculpt, cleanup). The mesh itself is saved next to the scan.
    var geometryRevision = 0

    var isUnedited: Bool { self == ScanEdits() }

    var tiltRotation: simd_quatf {
        get { simd_normalize(simd_quatf(vector: tilt)) }
        set { tilt = simd_normalize(newValue).vector }
    }

    /// Full rotation from the scan's frame to the edited frame.
    var rotation: simd_quatf { MeshOps.rotationY(degrees: yawDegrees) * tiltRotation }

    init() {}

    enum CodingKeys: String, CodingKey {
        case paint, finish, scale, yawDegrees, tilt, stretch, crop, labels, geometryRevision
    }

    /// Older saves lack the newer keys, so every key is optional.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paint = try c.decodeIfPresent(Paint.self, forKey: .paint)
        finish = try c.decodeIfPresent(Finish.self, forKey: .finish) ?? .original
        scale = try c.decodeIfPresent(Float.self, forKey: .scale) ?? 1
        yawDegrees = try c.decodeIfPresent(Float.self, forKey: .yawDegrees) ?? 0
        tilt = try c.decodeIfPresent(SIMD4<Float>.self, forKey: .tilt) ?? SIMD4(0, 0, 0, 1)
        stretch = try c.decodeIfPresent(SIMD3<Float>.self, forKey: .stretch) ?? SIMD3(1, 1, 1)
        crop = try c.decodeIfPresent(CropBox.self, forKey: .crop) ?? CropBox()
        labels = try c.decodeIfPresent([LabelItem].self, forKey: .labels) ?? []
        geometryRevision = try c.decodeIfPresent(Int.self, forKey: .geometryRevision) ?? 0
    }
}

enum ColorHex {
    static func rgb(_ hex: String) -> SIMD3<Float> {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let value = UInt32(s, radix: 16) else { return SIMD3(1, 1, 1) }
        return SIMD3(Float((value >> 16) & 0xFF), Float((value >> 8) & 0xFF), Float(value & 0xFF)) / 255
    }

    static func linear(_ hex: String) -> SIMD4<Float> {
        let c = rgb(hex)
        return SIMD4(TextureSampler.toLinear(c.x), TextureSampler.toLinear(c.y), TextureSampler.toLinear(c.z), 1)
    }

    static func color(_ hex: String) -> Color {
        let c = rgb(hex)
        return Color(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z))
    }

    static func hex(from color: Color) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(r), byte(g), byte(b))
    }
}
