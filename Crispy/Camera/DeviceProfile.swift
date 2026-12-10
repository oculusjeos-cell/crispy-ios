import Foundation

/// Which iPhone this is and how Crispy should shoot on it. Hardware facts come from the camera itself at run time
/// (formats, RAW support, sensor sizes); the model name is only for showing the user.
struct DeviceProfile: Equatable {
    var identifier: String
    var name: String

    static let current = DeviceProfile(identifier: machineIdentifier())

    init(identifier: String) {
        self.identifier = identifier
        name = Self.names[identifier] ?? Self.generationName(identifier)
    }

    /// iPhone generation from the identifier's major number (iPhone19,x is the 2026 iPhone 18 family).
    var generation: Int? {
        guard identifier.hasPrefix("iPhone"), let major = Int(identifier.dropFirst(6).split(separator: ",").first ?? "") else { return nil }
        return major - 1
    }

    private static func machineIdentifier() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    private static func generationName(_ identifier: String) -> String {
        guard identifier.hasPrefix("iPhone"), let major = Int(identifier.dropFirst(6).split(separator: ",").first ?? "") else {
            return "this device"
        }
        return major - 1 >= 11 ? "iPhone \(major - 1) series" : "iPhone"
    }

    private static let names: [String: String] = [
        "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12", "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13", "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus", "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus", "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus", "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,5": "iPhone 16e",
        "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone19,2": "iPhone 18 Pro", "iPhone19,3": "iPhone 18 Pro Max", "iPhone19,7": "iPhone 18 Pro Max",
    ]
}

/// How a shot is taken and developed for a given camera. Pure, so it is unit tested.
struct CaptureTuning: Equatable {
    enum Source: Equatable {
        /// Apple ProRAW at full sensor size, developed by Crispy (Pro iPhones).
        case proRAW
        /// Apple's fused HEIF at full size with Crispy's look on top (iPhones without ProRAW).
        case processed
    }

    var source: Source
    /// Size of the saved photo. ProRAW is captured at full sensor size and developed down to this, which is sharper
    /// and cleaner than a native capture at this size, and about twice as fast to develop and save as full size.
    var developMegapixels: Int
    var captureMegapixels: Int

    /// - Parameters:
    ///   - sizes: photo sizes the camera offers, in megapixels.
    ///   - proRAW: whether the camera can capture Apple ProRAW.
    ///   - requested: the user's resolution choice; 0 means Auto.
    static func make(sizes: [Int], proRAW: Bool, requested: Int) -> CaptureTuning {
        let largest = sizes.max() ?? 12
        let auto = largest >= 48 ? 24 : largest
        let develop = requested > 0 ? min(requested, largest) : auto
        if proRAW {
            // ProRAW comes in 12 or 48 MP; capture big whenever the result is bigger than 12.
            let capture = develop > 12 ? largest : (sizes.contains(12) ? 12 : largest)
            return CaptureTuning(source: .proRAW, developMegapixels: develop, captureMegapixels: capture)
        }
        let capture = sizes.filter { $0 >= develop }.min() ?? largest
        return CaptureTuning(source: .processed, developMegapixels: develop, captureMegapixels: capture)
    }

    /// Core Image RAW scale factor (per side) that turns the captured size into the saved size.
    var scaleFactor: Float {
        guard captureMegapixels > 0, developMegapixels < captureMegapixels else { return 1 }
        return Float((Double(developMegapixels) / Double(captureMegapixels)).squareRoot())
    }

    var summary: String {
        switch source {
        case .proRAW:
            developMegapixels < captureMegapixels
                ? "\(captureMegapixels) MP ProRAW, developed to \(developMegapixels) MP"
                : "\(captureMegapixels) MP ProRAW, developed at full size"
        case .processed:
            "\(developMegapixels) MP Photonic Engine photo with the Crispy look"
        }
    }
}

/// How long the last shot took at each step, shown in camera settings.
struct ShotTiming: Equatable {
    var captured: Double
    var developed: Double
    var saved: Double

    var text: String {
        String(format: "Last shot: in the camera roll %.1f s after the shutter (capture %.1f s, develop %.1f s, save %.1f s).",
               captured + developed + saved, captured, developed, saved)
    }
}
