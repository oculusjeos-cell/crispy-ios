import CoreGraphics
import CoreVideo
import Foundation

/// What Smart mode thinks the camera is looking at.
enum SmartScene: String, CaseIterable, Identifiable, Codable {
    case general, daySky, goldenHour, night, lowLight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "Auto"
        case .daySky: "Sky"
        case .goldenHour: "Golden"
        case .night: "Night"
        case .lowLight: "Low light"
        }
    }

    var symbol: String {
        switch self {
        case .general: "sparkles"
        case .daySky: "sun.max.fill"
        case .goldenHour: "sun.horizon.fill"
        case .night: "moon.stars.fill"
        case .lowLight: "lightbulb.fill"
        }
    }

    /// Most an underexposed shot is brightened in this scene. Night skies should stay dark.
    var maxLift: Float {
        switch self {
        case .night: 0.3
        case .lowLight: 0.7
        default: 0.5
        }
    }

    /// Scale on Apple's noise smoothing. Dark scenes keep more of it.
    var noiseReduction: Float {
        switch self {
        case .night: 0.95
        case .lowLight: 0.85
        default: 0.5
        }
    }
}

/// Everything scene detection looks at, reduced to numbers.
struct SceneSignals: Equatable {
    /// Scene brightness as EV at ISO 100 (bright sun about 15, indoors about 7, night below 3).
    var sceneEV: Double
    /// Top third of the frame: brightness 0...1, blue and warm color casts about -0.5...0.5, texture 0...1.
    var topBrightness: Double
    var topBlue: Double
    var topWarm: Double
    var topTexture: Double
    /// Local hour, a weak hint for golden hour.
    var hour: Int
    /// Scene labels from Vision, 0...1.
    var skyLabel: Double = 0
    var sunsetLabel: Double = 0
    var nightLabel: Double = 0

    static func ev(aperture: Double, seconds: Double, iso: Double) -> Double {
        guard aperture > 0, seconds > 0, iso > 0 else { return 8 }
        return log2(aperture * aperture / seconds) + log2(100 / iso)
    }
}

enum SceneClassifier {
    private static func ramp(_ x: Double, _ a: Double, _ b: Double) -> Double {
        guard b != a else { return x >= b ? 1 : 0 }
        return min(max((x - a) / (b - a), 0), 1)
    }

    /// Scores every scene 0...1 and returns the best with its score.
    static func classify(_ s: SceneSignals) -> (scene: SmartScene, confidence: Double) {
        let dark = 1 - ramp(s.sceneEV, 1.5, 4.5)
        let dim = ramp(s.sceneEV, 1.5, 3) * (1 - ramp(s.sceneEV, 4.5, 6.5))
        let bright = ramp(s.sceneEV, 8.5, 11)
        let smoothTop = 1 - ramp(s.topTexture, 0.06, 0.2)
        let goldenHourHint = [6, 7, 8, 16, 17, 18, 19].contains(s.hour) ? 0.1 : 0

        var scores: [SmartScene: Double] = [:]
        scores[.night] = max(dark * (0.6 + 0.4 * (1 - ramp(s.topBrightness, 0.1, 0.3))), s.nightLabel * dark)
        scores[.lowLight] = dim * 0.8
        let warmSky = ramp(s.topWarm, 0.03, 0.12) * ramp(s.topWarm - s.topBlue, 0, 0.08)
        scores[.goldenHour] = min(1, ramp(s.sceneEV, 6, 9) * max(warmSky * (0.55 + 0.45 * smoothTop), s.sunsetLabel)
            + goldenHourHint * warmSky)
        let blueSky = ramp(s.topBlue, 0.02, 0.1) * ramp(s.topBrightness, 0.35, 0.55)
        let brightCloud = ramp(s.topBrightness, 0.7, 0.9) * (1 - ramp(abs(s.topWarm), 0.04, 0.1))
        scores[.daySky] = bright * max(max(blueSky, brightCloud * 0.75) * (0.5 + 0.5 * smoothTop), s.skyLabel * 0.9)
        scores[.general] = 0.45

        let best = scores.max { $0.value < $1.value }!
        return (best.key, best.value)
    }
}

/// Keeps the scene from flickering: a new scene must win several updates in a row before it shows.
struct SceneStabilizer {
    private(set) var current: SmartScene = .general
    private var candidate: SmartScene = .general
    private var streak = 0
    var needed = 3
    var minConfidence = 0.5

    mutating func update(_ scene: SmartScene, confidence: Double) -> SmartScene {
        let next = confidence >= minConfidence ? scene : .general
        if next == current {
            streak = 0
            candidate = current
            return current
        }
        if next == candidate { streak += 1 } else { candidate = next; streak = 1 }
        // Very confident changes go through faster.
        if streak >= needed || (confidence > 0.85 && streak >= 2) {
            current = next
            streak = 0
        }
        return current
    }
}

enum SceneStats {
    /// Brightness, color cast and texture of the top third of a portrait 420 YCbCr frame.
    static func top(_ buffer: CVPixelBuffer) -> (brightness: Double, blue: Double, warm: Double, texture: Double)? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) >= 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), cRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let cw = CVPixelBufferGetWidthOfPlane(buffer, 1), ch = CVPixelBufferGetHeightOfPlane(buffer, 1)
        let y = UnsafeBufferPointer(start: yBase.assumingMemoryBound(to: UInt8.self), count: yRow * h)
        let c = UnsafeBufferPointer(start: cBase.assumingMemoryBound(to: UInt8.self), count: cRow * ch)
        return top(y: y, width: w, height: h, rowBytes: yRow, cbcr: c, chromaWidth: cw, chromaHeight: ch, chromaRowBytes: cRow)
    }

    static func top(y: UnsafeBufferPointer<UInt8>, width: Int, height: Int, rowBytes: Int,
                    cbcr: UnsafeBufferPointer<UInt8>, chromaWidth: Int, chromaHeight: Int, chromaRowBytes: Int)
        -> (brightness: Double, blue: Double, warm: Double, texture: Double) {
        let step = 8
        var lum = 0.0, tex = 0.0, n = 0.0
        var row = 0
        while row < max(1, height / 3) - 1 {
            var col = 0
            while col < width - 1 {
                let v = Int(y[row * rowBytes + col])
                lum += Double(v)
                tex += Double(abs(Int(y[row * rowBytes + col + 1]) - v) + abs(Int(y[(row + 1) * rowBytes + col]) - v))
                n += 1
                col += step
            }
            row += step
        }
        var cb = 0.0, cr = 0.0, m = 0.0
        row = 0
        while row < max(1, chromaHeight / 3) {
            var col = 0
            while col < chromaWidth {
                let i = row * chromaRowBytes + col * 2
                cb += Double(cbcr[i]) - 128
                cr += Double(cbcr[i + 1]) - 128
                m += 1
                col += step / 2
            }
            row += step / 2
        }
        guard n > 0, m > 0 else { return (0, 0, 0, 0) }
        return (lum / n / 255, cb / m / 255, cr / m / 255, min(1, tex / n / 255 * 4))
    }
}

/// Finds the sky in a small RGBA picture: smooth, sky colored pixels connected to the top edge.
/// Returns one byte per pixel, 255 for sky.
enum SkyMask {
    static func compute(rgba: [UInt8], width: Int, height: Int, scene: SmartScene) -> [UInt8] {
        let count = width * height
        guard width > 2, height > 2, rgba.count >= count * 4 else { return [UInt8](repeating: 0, count: max(count, 0)) }
        var lum = [Int](repeating: 0, count: count)
        for i in 0..<count {
            lum[i] = (54 * Int(rgba[i * 4]) + 183 * Int(rgba[i * 4 + 1]) + 19 * Int(rgba[i * 4 + 2])) >> 8
        }
        func isSkyLike(_ i: Int) -> Bool {
            let x = i % width, yy = i / width
            let r = Int(rgba[i * 4]), g = Int(rgba[i * 4 + 1]), b = Int(rgba[i * 4 + 2])
            let l = lum[i]
            let right = x + 1 < width ? lum[i + 1] : l
            let below = yy + 1 < height ? lum[i + width] : l
            let texture = abs(right - l) + abs(below - l)
            let maxC = max(r, g, b), minC = min(r, g, b)
            switch scene {
            case .night:
                return texture < 40 && l < 90
            case .goldenHour:
                return texture < 22 && l > 50 && (r - b > 10 || b - r > 8 || maxC - minC < 25)
            default:
                guard texture < 18 else { return false }
                let blue = b - r > 12 && b >= g - 10 && l > 80
                let cloud = l > 170 && maxC - minC < 30
                return blue || cloud
            }
        }
        var mask = [UInt8](repeating: 0, count: count)
        var queue: [Int] = []
        queue.reserveCapacity(count / 2)
        for x in 0..<width where isSkyLike(x) {
            mask[x] = 255
            queue.append(x)
        }
        var head = 0
        while head < queue.count {
            let i = queue[head]
            head += 1
            let x = i % width
            for n in [i - width, i + width, x > 0 ? i - 1 : -1, x + 1 < width ? i + 1 : -1] where n >= 0 && n < count {
                if mask[n] == 0, isSkyLike(n) {
                    mask[n] = 255
                    queue.append(n)
                }
            }
        }
        // A sliver isn't a sky.
        let covered = mask.lazy.filter { $0 > 0 }.count
        if covered < count * 3 / 100 { return [UInt8](repeating: 0, count: count) }
        return mask
    }
}

/// Classifier labels from Vision mapped onto the scenes that matter.
enum SceneLabels {
    static func scores(_ labels: [(String, Float)]) -> (sky: Double, sunset: Double, night: Double) {
        var sky = 0.0, sunset = 0.0, night = 0.0
        for (id, conf) in labels {
            let c = Double(conf)
            let name = id.lowercased()
            if name.contains("sunset") || name.contains("sunrise") { sunset = max(sunset, c) }
            if name.contains("night") || name.contains("star") || name.contains("aurora") { night = max(night, c) }
            if name == "sky" || name.contains("blue_sky") || name.contains("cloud") { sky = max(sky, c) }
        }
        return (sky, sunset, night)
    }
}
