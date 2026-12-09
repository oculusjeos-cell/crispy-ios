import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO

/// How a photo is developed. Every look starts from the sensor's RAW data with Apple's local tone mapping, heavy
/// noise smoothing and HDR boost turned off, so detail and natural contrast survive.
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

    struct Recipe: Equatable {
        var boost: Float
        var shadowBoost: Float
        var noiseReduction: Float
        var sharpness: Float
        var contrast: Float
        var saturation: Float
        var vibrance: Float
    }

    var recipe: Recipe {
        switch self {
        case .natural:
            Recipe(boost: 0.72, shadowBoost: 0.35, noiseReduction: 0.12, sharpness: 0.22, contrast: 1.0,
                   saturation: 1.0, vibrance: 0.06)
        case .rich:
            Recipe(boost: 0.95, shadowBoost: 0.25, noiseReduction: 0.12, sharpness: 0.28, contrast: 1.06,
                   saturation: 1.12, vibrance: 0.12)
        case .mono:
            Recipe(boost: 0.9, shadowBoost: 0.3, noiseReduction: 0.1, sharpness: 0.3, contrast: 1.1,
                   saturation: 0, vibrance: 0)
        }
    }
}

enum RawDeveloper {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    enum DevelopError: Error { case unreadable, encode }

    /// Develops DNG data (Apple ProRAW or Bayer RAW) into a full size HEIC.
    static func develop(_ dng: Data, look: Look, quality: Double = 0.92) throws -> Data {
        guard let raw = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image") else {
            throw DevelopError.unreadable
        }
        configure(raw, recipe: look.recipe)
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

    static func configure(_ raw: CIRAWFilter, recipe: Look.Recipe) {
        if raw.isLocalToneMapSupported { raw.localToneMapAmount = 0 }
        raw.boostAmount = recipe.boost
        raw.boostShadowAmount = recipe.shadowBoost
        raw.extendedDynamicRangeAmount = 0
        if raw.isLuminanceNoiseReductionSupported {
            raw.luminanceNoiseReductionAmount = min(raw.luminanceNoiseReductionAmount, recipe.noiseReduction)
        }
        if raw.isSharpnessSupported { raw.sharpnessAmount = recipe.sharpness }
        if raw.isDetailSupported { raw.detailAmount = max(raw.detailAmount, 0.5) }
        if raw.isMoireReductionSupported { raw.moireReductionAmount = max(raw.moireReductionAmount, 0.5) }
        if raw.isLensCorrectionSupported { raw.isLensCorrectionEnabled = true }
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

    /// A small preview of encoded image data, for the last shot button.
    static func thumbnail(_ data: Data, maxPixel: Int = 240) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
