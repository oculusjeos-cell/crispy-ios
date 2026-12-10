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
    /// Export context per Apple's guidance for one-shot full-size renders: no intermediate cache, and a bigger
    /// memory budget than the 256 MB default so large photos render in fewer, faster passes.
    private static let context = CIContext(options: [.cacheIntermediates: false, .memoryLimit: 1024])

    /// Builds the look's filter graphs once at launch, so the first shot isn't slower than the rest.
    static func warmUp() {
        DispatchQueue.global(qos: .utility).async {
            let tile = CIImage(color: CIColor(red: 0.4, green: 0.5, blue: 0.7)).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 48))
            for scene in [SmartScene.general, .daySky, .goldenHour] {
                let image = finish(SceneLook.apply(scene, to: tile, mono: false, context: context), recipe: Look.natural.recipe)
                _ = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!, options: [:])
            }
        }
    }

    enum DevelopError: Error { case unreadable, encode }

    /// Develops DNG data (Apple ProRAW or Bayer RAW) into a full size HEIC.
    /// `scale` (per side, 0...1) develops a 48 MP capture straight to a smaller size, which decodes only what's
    /// needed: sharper and cleaner than a native capture at that size, and much faster than full size.
    static func develop(_ dng: Data, look: Look, scene: SmartScene = .general, intensity: Float = 1, enhanced: Bool = true,
                        quality: Double = 0.9, scale: Float = 1) throws -> Data {
        guard let raw = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image") else {
            throw DevelopError.unreadable
        }
        if scale < 0.99 { raw.scaleFactor = max(0.25, scale) }
        configure(raw, recipe: look.recipe)
        if raw.isLuminanceNoiseReductionSupported, scene.noiseReduction > look.recipe.noiseReduction {
            raw.luminanceNoiseReductionAmount *= scene.noiseReduction / max(look.recipe.noiseReduction, 0.01)
        }
        raw.exposure += min(autoExposure(raw), scene.maxLift)
        guard let developed = raw.outputImage else { throw DevelopError.unreadable }
        let styled = SceneLook.apply(scene, to: developed, mono: look == .mono, context: context,
                                     intensity: intensity, enhanced: enhanced)
        let image = finish(styled, recipe: look.recipe)
        let space = CGColorSpace(name: look == .mono ? CGColorSpace.sRGB : CGColorSpace.displayP3)!
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality,
        ]
        guard let heic = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: space, options: options) else {
            throw DevelopError.encode
        }
        return heic
    }

    /// Puts the Crispy scene look on a photo Apple already processed (iPhones without ProRAW). Keeps the
    /// photo's own color space and gain map handling simple: the look is applied in display P3.
    static func developProcessed(_ data: Data, look: Look, scene: SmartScene, intensity: Float, enhanced: Bool,
                                 quality: Double = 0.9) throws -> Data {
        guard var image = CIImage(data: data, options: [.applyOrientationProperty: true]) else { throw DevelopError.unreadable }
        let properties = image.properties
        image = SceneLook.apply(scene, to: image, mono: look == .mono, context: context, intensity: intensity, enhanced: enhanced)
        if look == .mono { image = finish(image, recipe: look.recipe) }
        let space = CGColorSpace(name: CGColorSpace.displayP3)!
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality,
        ]
        // Keep the camera's metadata (EXIF, location); the pixels are already upright.
        var meta = properties
        meta[kCGImagePropertyOrientation as String] = 1
        image = image.settingProperties(meta)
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
        context.render(pixel, toBitmap: &rgba, rowBytes: 4, bounds: CGRect(origin: pixel.extent.origin, size: CGSize(width: 1, height: 1)),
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

    static var sharedContext: CIContext { context }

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

/// Scene looks for Smart mode, applied after the RAW develop. Sky changes go through a sky mask so the ground
/// and people stay natural.
enum SceneLook {
    /// The scene look at a strength (0 none, 1 full). Enhanced also gives general scenes a little pop.
    static func apply(_ scene: SmartScene, to image: CIImage, mono: Bool, context: CIContext,
                      intensity: Float = 1, enhanced: Bool = true) -> CIImage {
        guard intensity > 0.01, !image.extent.isInfinite, image.extent.width > 16 else { return image }
        let styled: CIImage
        if scene == .general {
            guard enhanced else { return image }
            styled = image.vibrance(0.1).clarity(radius: 18 * image.extent.width / 4000, amount: 0.15).cropped(to: image.extent)
        } else {
            styled = fullLook(scene, to: image, mono: mono, context: context)
        }
        return mix(image, styled, intensity)
    }

    /// Blends from `base` (0) to `styled` (1).
    static func mix(_ base: CIImage, _ styled: CIImage, _ amount: Float) -> CIImage {
        guard amount < 0.999 else { return styled }
        let f = CIFilter.dissolveTransition()
        f.inputImage = base
        f.targetImage = styled
        f.time = amount
        return f.outputImage?.cropped(to: base.extent) ?? styled
    }

    /// A light version of the scene look for the live viewfinder: same color moves, with a soft top gradient
    /// standing in for the sky mask so it stays fast.
    static func preview(_ scene: SmartScene, to image: CIImage, intensity: Float, enhanced: Bool) -> CIImage {
        guard intensity > 0.01, !image.extent.isInfinite else { return image }
        let extent = image.extent
        let styled: CIImage
        switch scene {
        case .general:
            guard enhanced else { return image }
            styled = image.vibrance(0.1)
        case .daySky:
            let sky = image.exposure(-0.3).vibrance(0.2).channels(r: 0.97, g: 1.0, b: 1.04)
            styled = sky.blended(over: image.vibrance(0.06), mask: topGradient(extent))
        case .goldenHour:
            let base = image.channels(r: 1.05, g: 1.01, b: 0.93).sCurve()
            styled = base.exposure(-0.15).vibrance(0.25).blended(over: base, mask: topGradient(extent))
        case .night:
            styled = image.saturation(0.75).blended(over: image, mask: topGradient(extent))
        case .lowLight:
            return image
        }
        return mix(image, styled.cropped(to: extent), intensity)
    }

    private static func topGradient(_ extent: CGRect) -> CIImage {
        let g = CIFilter.linearGradient()
        g.point0 = CGPoint(x: extent.midX, y: extent.maxY)
        g.point1 = CGPoint(x: extent.midX, y: extent.minY + extent.height * 0.45)
        g.color0 = CIColor(red: 1, green: 1, blue: 1)
        g.color1 = CIColor(red: 0, green: 0, blue: 0)
        return (g.outputImage ?? CIImage(color: .white)).cropped(to: extent)
    }

    private static func fullLook(_ scene: SmartScene, to image: CIImage, mono: Bool, context: CIContext) -> CIImage {
        let extent = image.extent
        let mask = skyMask(for: image, scene: scene, context: context)
        let px = extent.width / 4000
        switch scene {
        case .daySky:
            // Richer sky: a little darker, cooler, more cloud definition. Gentle highlight roll-off everywhere.
            let base = highlights(image, amount: 0.9, shadows: 0.05).vibrance(0.06)
            guard let mask else { return base }
            let sky = base.exposure(-0.4).clarity(radius: 24 * px, amount: 0.35).vibrance(0.2)
                .channels(r: 0.97, g: 1.0, b: 1.04)
            return sky.blended(over: base, mask: mask).cropped(to: extent)
        case .goldenHour:
            // Warm and cinematic: protect the sun, lift shadows a touch, pop warm clouds.
            var base = highlights(image, amount: 0.78, shadows: 0.15)
            if !mono { base = base.channels(r: 1.05, g: 1.01, b: 0.93) }
            base = base.sCurve()
            guard let mask else { return base.cropped(to: extent) }
            let sky = base.exposure(-0.2).clarity(radius: 24 * px, amount: 0.4).vibrance(0.25)
            return sky.blended(over: base, mask: mask).cropped(to: extent)
        case .night:
            // Keep the sky dark and clean: tame orange light pollution and make stars a little crisper.
            guard let mask else { return image }
            let sky = image.saturation(0.7).clarity(radius: max(1, 1.5 * px), amount: 0.6)
            return sky.blended(over: image, mask: mask).cropped(to: extent)
        case .lowLight:
            return highlights(image, amount: 0.95, shadows: 0.1)
        case .general:
            return image
        }
    }

    private static func highlights(_ image: CIImage, amount: Float, shadows: Float) -> CIImage {
        let f = CIFilter.highlightShadowAdjust()
        f.inputImage = image
        f.highlightAmount = amount
        f.shadowAmount = shadows
        return f.outputImage?.cropped(to: image.extent) ?? image
    }

    /// A soft full size sky mask, or nil when there's no sky to speak of.
    static func skyMask(for image: CIImage, scene: SmartScene, context: CIContext) -> CIImage? {
        let extent = image.extent
        let w = 256, h = max(8, Int((CGFloat(w) * extent.height / extent.width).rounded()))
        let scale = CGFloat(w) / extent.width
        let small = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
            .scaledBy(x: scale, y: scale))
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &rgba, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        // Bitmaps from Core Image (and images made from bitmaps) put the top row first, which the finder expects.
        let bits = SkyMask.compute(rgba: rgba, width: w, height: h, scene: scene)
        guard bits.contains(255) else { return nil }
        let maskImage = CIImage(bitmapData: Data(bits), bytesPerRow: w, size: CGSize(width: w, height: h),
                                format: .L8, colorSpace: nil)
        let up = maskImage.transformed(by: CGAffineTransform(scaleX: extent.width / CGFloat(w), y: extent.height / CGFloat(h))
            .concatenating(CGAffineTransform(translationX: extent.minX, y: extent.minY)))
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = up.clampedToExtent()
        blur.radius = Float(extent.width / CGFloat(w) * 2.5)
        return blur.outputImage?.cropped(to: extent)
    }
}

private extension CIImage {
    func exposure(_ ev: Float) -> CIImage {
        let f = CIFilter.exposureAdjust()
        f.inputImage = self
        f.ev = ev
        return f.outputImage ?? self
    }

    func vibrance(_ amount: Float) -> CIImage {
        let f = CIFilter.vibrance()
        f.inputImage = self
        f.amount = amount
        return f.outputImage ?? self
    }

    func saturation(_ amount: Float) -> CIImage {
        let f = CIFilter.colorControls()
        f.inputImage = self
        f.saturation = amount
        f.contrast = 1
        f.brightness = 0
        return f.outputImage ?? self
    }

    /// Local contrast: a wide, gentle unsharp mask.
    func clarity(radius: CGFloat, amount: Float) -> CIImage {
        let f = CIFilter.unsharpMask()
        f.inputImage = self.clampedToExtent()
        f.radius = Float(radius)
        f.intensity = amount
        return f.outputImage?.cropped(to: extent) ?? self
    }

    func channels(r: CGFloat, g: CGFloat, b: CGFloat) -> CIImage {
        let f = CIFilter.colorMatrix()
        f.inputImage = self
        f.rVector = CIVector(x: r, y: 0, z: 0, w: 0)
        f.gVector = CIVector(x: 0, y: g, z: 0, w: 0)
        f.bVector = CIVector(x: 0, y: 0, z: b, w: 0)
        f.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return f.outputImage ?? self
    }

    /// A mild film like S curve.
    func sCurve() -> CIImage {
        let f = CIFilter.toneCurve()
        f.inputImage = self
        f.point0 = CGPoint(x: 0, y: 0)
        f.point1 = CGPoint(x: 0.25, y: 0.225)
        f.point2 = CGPoint(x: 0.5, y: 0.5)
        f.point3 = CGPoint(x: 0.75, y: 0.775)
        f.point4 = CGPoint(x: 1, y: 1)
        return f.outputImage ?? self
    }

    func blended(over background: CIImage, mask: CIImage) -> CIImage {
        let f = CIFilter.blendWithMask()
        f.inputImage = self
        f.backgroundImage = background
        f.maskImage = mask
        return f.outputImage ?? background
    }
}
