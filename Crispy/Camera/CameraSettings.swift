import CoreGraphics
import Foundation

/// What the shutter saves.
enum PhotoFormat: String, CaseIterable, Identifiable, Codable {
    /// RAW from the sensor, developed by Crispy into a natural HEIC. The default.
    case crispy
    /// Apple ProRAW DNG, untouched.
    case proRAW
    /// Single frame Bayer RAW DNG, straight off the sensor.
    case bayerRAW
    /// Apple's own processing (Smart HDR, Deep Fusion) saved as HEIF.
    case heif
    /// Apple's own processing saved as JPEG.
    case jpeg

    var id: String { rawValue }

    var title: String {
        switch self {
        case .crispy: "Crispy RAW"
        case .proRAW: "ProRAW"
        case .bayerRAW: "Sensor RAW"
        case .heif: "HEIF"
        case .jpeg: "JPEG"
        }
    }

    var short: String {
        switch self {
        case .crispy: "CRISPY"
        case .proRAW: "PRORAW"
        case .bayerRAW: "RAW"
        case .heif: "HEIF"
        case .jpeg: "JPEG"
        }
    }

    var detail: String {
        switch self {
        case .crispy: "RAW developed by Crispy. Natural, sharp, no heavy smoothing."
        case .proRAW: "Apple ProRAW DNG for editing later. Big files."
        case .bayerRAW: "One frame, pure sensor data. Most natural in good light."
        case .heif: "Apple's processing with Smart HDR. Small files."
        case .jpeg: "Apple's processing, most compatible."
        }
    }

    var usesRAW: Bool { self == .crispy || self == .proRAW || self == .bayerRAW }
    var isProcessedByApple: Bool { self == .heif || self == .jpeg }
}

enum FlashSetting: String, CaseIterable, Identifiable, Codable {
    case off, auto, on
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .off: "bolt.slash.fill"
        case .auto: "bolt.badge.automatic.fill"
        case .on: "bolt.fill"
        }
    }
    var next: FlashSetting {
        switch self {
        case .off: .auto
        case .auto: .on
        case .on: .off
        }
    }
}

enum Processing: String, CaseIterable, Identifiable, Codable {
    /// Full multi frame processing (Smart HDR, Deep Fusion). Slowest, best detail.
    case quality
    case balanced
    /// Fastest shot to shot.
    case speed
    var id: String { rawValue }
    var title: String {
        switch self {
        case .quality: "Max quality"
        case .balanced: "Balanced"
        case .speed: "Fastest"
        }
    }
}

enum VideoResolution: String, CaseIterable, Identifiable, Codable {
    case uhd4K, hd1080, hd720
    var id: String { rawValue }
    var title: String {
        switch self {
        case .uhd4K: "4K"
        case .hd1080: "1080p"
        case .hd720: "720p"
        }
    }
    var size: (width: Int32, height: Int32) {
        switch self {
        case .uhd4K: (3840, 2160)
        case .hd1080: (1920, 1080)
        case .hd720: (1280, 720)
        }
    }
}

enum VideoColor: String, CaseIterable, Identifiable, Codable {
    /// HDR (HLG, Dolby Vision on iPhone).
    case hdr
    case sdr
    /// Apple Log for grading.
    case log
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hdr: "HDR"
        case .sdr: "SDR"
        case .log: "Log"
        }
    }
}

enum VideoCodec: String, CaseIterable, Identifiable, Codable {
    case hevc, h264, proRes
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hevc: "HEVC"
        case .h264: "H.264"
        case .proRes: "ProRes"
        }
    }
}

enum Stabilization: String, CaseIterable, Identifiable, Codable {
    case auto, off, standard, cinematic, cinematicExtended
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: "Auto"
        case .off: "Off"
        case .standard: "Standard"
        case .cinematic: "Cinematic"
        case .cinematicExtended: "Action"
        }
    }
}

enum CameraMode: String, Codable {
    case photo, video
}

/// Every camera setting the user can change. Defaults aim for the best possible quality.
struct CameraSettings: Codable, Equatable {
    var format: PhotoFormat = .crispy
    /// Smart mode: detect the scene (sky, golden hour, night, low light) and develop for it.
    var smart = true
    /// Enhanced looks lean in (richer skies, more pop); Natural keeps them subtle.
    var enhanced = true
    /// How strongly the scene look is applied, 0...1.
    var strength = 0.8
    /// Show the final look live in the viewfinder.
    var liveLook = true
    var keepRAW = false
    /// Megapixels to capture at. 0 means the largest the lens can do.
    var megapixels = 0
    var processing: Processing = .quality
    var flash: FlashSetting = .off
    var timer = 0
    var zeroShutterLag = true

    var videoResolution: VideoResolution = .uhd4K
    var frameRate = 30
    var videoColor: VideoColor = .hdr
    var codec: VideoCodec = .hevc
    var stabilization: Stabilization = .auto
    var recordAudio = true

    var grid = true
    var level = true
    var histogram = true
    var peaking = true
    var zebras = false
    var mirrorFront = true

    static let best = CameraSettings()

    /// Strength the scene look is applied at, after the Natural or Enhanced choice.
    var lookIntensity: Float { Float(strength) * (enhanced ? 1 : 0.55) }
    static let timers = [0, 3, 10]
    static let frameRates = [24, 25, 30, 60, 120, 240]

    init() {}

    // Decode field by field so a newer or older saved copy never resets everything.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CameraSettings()
        format = (try? c.decode(PhotoFormat.self, forKey: .format)) ?? d.format
        smart = (try? c.decode(Bool.self, forKey: .smart)) ?? d.smart
        enhanced = (try? c.decode(Bool.self, forKey: .enhanced)) ?? d.enhanced
        strength = min(max((try? c.decode(Double.self, forKey: .strength)) ?? d.strength, 0), 1)
        liveLook = (try? c.decode(Bool.self, forKey: .liveLook)) ?? d.liveLook
        keepRAW = (try? c.decode(Bool.self, forKey: .keepRAW)) ?? d.keepRAW
        megapixels = (try? c.decode(Int.self, forKey: .megapixels)) ?? d.megapixels
        processing = (try? c.decode(Processing.self, forKey: .processing)) ?? d.processing
        flash = (try? c.decode(FlashSetting.self, forKey: .flash)) ?? d.flash
        timer = (try? c.decode(Int.self, forKey: .timer)) ?? d.timer
        zeroShutterLag = (try? c.decode(Bool.self, forKey: .zeroShutterLag)) ?? d.zeroShutterLag
        videoResolution = (try? c.decode(VideoResolution.self, forKey: .videoResolution)) ?? d.videoResolution
        frameRate = (try? c.decode(Int.self, forKey: .frameRate)) ?? d.frameRate
        videoColor = (try? c.decode(VideoColor.self, forKey: .videoColor)) ?? d.videoColor
        codec = (try? c.decode(VideoCodec.self, forKey: .codec)) ?? d.codec
        stabilization = (try? c.decode(Stabilization.self, forKey: .stabilization)) ?? d.stabilization
        recordAudio = (try? c.decode(Bool.self, forKey: .recordAudio)) ?? d.recordAudio
        grid = (try? c.decode(Bool.self, forKey: .grid)) ?? d.grid
        level = (try? c.decode(Bool.self, forKey: .level)) ?? d.level
        histogram = (try? c.decode(Bool.self, forKey: .histogram)) ?? d.histogram
        peaking = (try? c.decode(Bool.self, forKey: .peaking)) ?? d.peaking
        zebras = (try? c.decode(Bool.self, forKey: .zebras)) ?? d.zebras
        mirrorFront = (try? c.decode(Bool.self, forKey: .mirrorFront)) ?? d.mirrorFront
    }

    private static let key = "camera.settings.v2"

    static func load(_ defaults: UserDefaults = .standard) -> CameraSettings {
        guard let data = defaults.data(forKey: key),
              var s = try? JSONDecoder().decode(CameraSettings.self, from: data) else {
            var s = CameraSettings()
            // Carry over the 1.0 RAW preferences.
            s.keepRAW = defaults.bool(forKey: "camera.keepRAW")
            if defaults.bool(forKey: "camera.pureSensor") { s.format = .bayerRAW }
            return s
        }
        if !timers.contains(s.timer) { s.timer = 0 }
        return s
    }

    func save(_ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

/// A capture format, reduced to what matters for picking one. Lets the choice be tested without a camera.
struct FormatSpec: Equatable {
    var width: Int32
    var height: Int32
    var maxFrameRate: Double
    var supportsHDR: Bool
    var supportsLog: Bool
    var isBinned: Bool = false
}

enum FormatPicker {
    /// The best format for a video setting, or nil when nothing comes close.
    /// Prefers an exact size, then the needed frame rate, then the color mode, then full (unbinned) readout.
    static func pick(_ formats: [FormatSpec], resolution: VideoResolution, frameRate: Int, color: VideoColor) -> Int? {
        let want = resolution.size
        func score(_ f: FormatSpec) -> Double {
            var s = 0.0
            if f.width == want.width && f.height == want.height { s += 1000 } else {
                // Same aspect, nearest size.
                let aspect = Double(f.width) / Double(max(f.height, 1))
                if abs(aspect - 16.0 / 9.0) > 0.02 { return -.infinity }
                s -= abs(Double(f.width - want.width)) / 10
            }
            if f.maxFrameRate + 0.5 >= Double(frameRate) { s += 500 } else { s -= (Double(frameRate) - f.maxFrameRate) * 5 }
            switch color {
            case .hdr: if f.supportsHDR { s += 100 }
            case .log: if f.supportsLog { s += 100 }
            case .sdr: if !f.supportsHDR && !f.supportsLog { s += 50 }
            }
            if !f.isBinned { s += 20 }
            // Among equals, the lowest max frame rate tends to give the cleanest image.
            s -= f.maxFrameRate / 100
            return s
        }
        var best: (Int, Double)?
        for (i, f) in formats.enumerated() {
            let s = score(f)
            guard s.isFinite else { continue }
            if best == nil || s > best!.1 { best = (i, s) }
        }
        return best?.0
    }

    /// Frame rates a set of formats can deliver at a size.
    static func frameRates(_ formats: [FormatSpec], resolution: VideoResolution) -> [Int] {
        let want = resolution.size
        let top = formats.filter { $0.width == want.width && $0.height == want.height }.map(\.maxFrameRate).max() ?? 30
        return CameraSettings.frameRates.filter { Double($0) <= top + 0.5 }
    }
}

enum ExposureMath {
    /// Exposure bias change for a vertical drag, in EV. Dragging up brightens; a full 300 pt drag is about 3 EV.
    static func bias(start: Float, dragY: CGFloat, range: ClosedRange<Float>) -> Float {
        let next = start - Float(dragY / 100)
        return min(max(next, range.lowerBound), range.upperBound)
    }

    /// Zoom after a pinch, clamped to what the lens allows.
    static func zoom(start: CGFloat, scale: CGFloat, range: ClosedRange<CGFloat>) -> CGFloat {
        min(max(start * scale, range.lowerBound), range.upperBound)
    }

    static func megapixels(width: Int32, height: Int32) -> Int {
        Int(Double(width) * Double(height) / 1_000_000)
    }
}

enum DurationFormat {
    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
            : String(format: "%02d:%02d", s / 60, s % 60)
    }
}
