import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO

/// How a photo is developed. Every look starts from Apple's own rendering of the RAW, so brightness and dynamic
/// range match the built in Camera, with the heavy noise smoothing dialed back so real detail survives.
enum Look: String, CaseIterable, Identifiable, Codable {
    case natural, rich, mono

    var id: String { rawValue }
    var title: String {
        switch self {
        case .natural: "Natural"
        case .rich: "Rich"
        case .mono: "Mono"
        }
    }

    var symbol: String {
        switch self {
        case .natural: "leaf"
        case .rich: "sun.max"
        case .mono: "circle.lefthalf.filled"
        }
    }

    /// How far a look moves away from Apple's own rendering of the RAW. Scales of 1 keep Apple's value.
    struct Recipe: Equatable {
        /// Scale on Apple's local tone mapping (the HDR look that keeps skies and shadows visible).
        var localToneMap: Float
        /// Scale on Apple's shadow lift.
        var shadowBoost: Float
        /// Scale on Apple's noise smoothing. Below 1 keeps more real texture.
        var noiseReduction: Float
        /// Added to Apple's sharpening.
        var sharpness: Float
        var contrast: Float
        var saturation: Float
        var vibrance: Float
    }

    var recipe: Recipe {
        switch self {
        case .natural:
            Recipe(localToneMap: 0.85, shadowBoost: 1.0, noiseReduction: 0.5, sharpness: 0.08, contrast: 1.0,
                   saturation: 1.0, vibrance: 0.05)
        case .rich:
            Recipe(localToneMap: 1.0, shadowBoost: 1.0, noiseReduction: 0.5, sharpness: 0.12, contrast: 1.05,
                   saturation: 1.1, vibrance: 0.14)
        case .mono:
            Recipe(localToneMap: 0.9, shadowBoost: 0.9, noiseReduction: 0.45, sharpness: 0.15, contrast: 1.1,
                   saturation: 0, vibrance: 0)
        }
    }
}

enum RawDeveloper {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    enum DevelopError: Error { case unreadable, encode }

    /// Develops DNG data (Apple ProRAW or Bayer RAW) into a full size HEIC.
    static func develop(_ dng: Data, look: Look, quality: Double = 0.9) throws -> Data {
        guard let raw = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image") else {
            throw DevelopError.unreadable
        }
        configure(raw, recipe: look.recipe)
        raw.exposure += autoExposure(raw)
        guard let developed = raw.outputImage else { throw DevelopError.unreadable }
        let image = finish(developed, recipe: look.recipe)
        let space = CGColorSpace(name: look == .mono ? CGColorSpace.sRGB : CGColorSpace.displayP3)!
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality,
        ]
        guard let heic = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: space, options: options) else {
            throw DevelopError.encode
        }
        return heic
    }

    /// Starts from Apple's own rendering stored in the DNG (tone curve, local tone map, shadow lift, baseline
    /// exposure), so brightness matches the built in Camera, then dials back the smoothing that smears detail.
    static func configure(_ raw: CIRAWFilter, recipe: Look.Recipe) {
        if raw.isLocalToneMapSupported { raw.localToneMapAmount = raw.localToneMapAmount * recipe.localToneMap }
        raw.boostShadowAmount = raw.boostShadowAmount * recipe.shadowBoost
        raw.extendedDynamicRangeAmount = 0
        if raw.isLuminanceNoiseReductionSupported {
            raw.luminanceNoiseReductionAmount = raw.luminanceNoiseReductionAmount * recipe.noiseReduction
        }
        if raw.isSharpnessSupported { raw.sharpnessAmount = min(1, raw.sharpnessAmount + recipe.sharpness) }
        if raw.isDetailSupported { raw.detailAmount = max(raw.detailAmount, 0.5) }
        if raw.isMoireReductionSupported { raw.moireReductionAmount = max(raw.moireReductionAmount, 0.5) }
        if raw.isLensCorrectionSupported { raw.isLensCorrectionEnabled = true }
    }

    /// Measures a tiny render and returns how many stops to brighten it, so a dim room or a bright subject
    /// against a dark background doesn't come out murky. Never darkens; Apple's exposure already guards highlights.
    static func autoExposure(_ raw: CIRAWFilter) -> Float {
        let full = raw.scaleFactor
        raw.scaleFactor = 0.0625
        defer { raw.scaleFactor = full }
        guard let small = raw.outputImage, !small.extent.isInfinite, !small.extent.isEmpty else { return 0 }
        let average = CIFilter.areaAverage()
        average.inputImage = small
        average.extent = small.extent
        guard let pixel = average.outputImage else { return 0 }
        var rgba = [UInt8](repeating: 0, count: 4)
        context.render(pixel, toBitmap: &rgba, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let mean = (0.2126 * Float(rgba[0]) + 0.7152 * Float(rgba[1]) + 0.0722 * Float(rgba[2])) / 255
        return exposureLift(meanBrightness: mean)
    }

    /// Stops to add for a picture whose average display brightness (0...1, sRGB encoded) is `mean`.
    /// Aims for a midtone a little brighter than middle grey, moves only part of the way, and caps the lift.
    static func exposureLift(meanBrightness mean: Float) -> Float {
        guard mean > 0.005 else { return 0 }
        let target: Float = 0.44
        guard mean < target else { return 0 }
        let linearMean = pow(mean, 2.2), linearTarget = pow(target, 2.2)
        let stops = log2(linearTarget / linearMean) * 0.6
        return min(max(stops, 0), 0.7)
    }

    static func finish(_ image: CIImage, recipe: Look.Recipe) -> CIImage {
        var out = image
        if recipe.vibrance != 0 {
            let vibrance = CIFilter.vibrance()
            vibrance.inputImage = out
            vibrance.amount = recipe.vibrance
            out = vibrance.outputImage ?? out
        }
        if recipe.contrast != 1 || recipe.saturation != 1 {
            let controls = CIFilter.colorControls()
            controls.inputImage = out
            controls.contrast = recipe.contrast
            controls.saturation = recipe.saturation
            controls.brightness = 0
            out = controls.outputImage ?? out
        }
        return out
    }

    /// A small preview of encoded image data, for the last shot button. `fast` uses the file's embedded preview
    /// when it has one (a DNG always does), which takes milliseconds instead of decoding the whole photo.
    static func thumbnail(_ data: Data, maxPixel: Int = 240, fast: Bool = false) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            fast ? kCGImageSourceCreateThumbnailFromImageIfAbsent : kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
