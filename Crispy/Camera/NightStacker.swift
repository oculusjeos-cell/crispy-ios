import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import Vision

/// Night mode: several RAW frames, lined up and averaged so noise drops while stars and lights stay sharp.
enum NightStacker {
    enum StackError: Error { case noFrames, encode }

    /// Frames to take for a night shot.
    static func frameCount(sensorRAW: Bool) -> Int { sensorRAW ? 8 : 4 }

    /// Develops each DNG the same way, stacks them and finishes with the night look.
    static func develop(_ dngs: [Data], look: Look, intensity: Float = 1, enhanced: Bool = true,
                        quality: Double = 0.9) throws -> Data {
        let context = RawDeveloper.sharedContext
        var frames: [CIImage] = []
        for dng in dngs {
            guard let raw = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image") else { continue }
            RawDeveloper.configure(raw, recipe: look.recipe)
            // Averaging does the noise work, so per frame smoothing stays light and detail survives.
            if raw.isLuminanceNoiseReductionSupported { raw.luminanceNoiseReductionAmount *= 0.4 }
            if let image = raw.outputImage { frames.append(image) }
        }
        guard !frames.isEmpty else { throw StackError.noFrames }
        let stacked = stack(frames, context: context)
        let styled = SceneLook.apply(.night, to: stacked, mono: look == .mono, context: context,
                                     intensity: max(intensity, 0.5), enhanced: enhanced)
        let image = RawDeveloper.finish(styled, recipe: look.recipe)
        let space = CGColorSpace(name: look == .mono ? CGColorSpace.sRGB : CGColorSpace.displayP3)!
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality,
        ]
        guard let heic = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: space, options: options) else {
            throw StackError.encode
        }
        return heic
    }

    /// Lines every frame up with the middle one and averages them. Output has the middle frame's extent.
    static func stack(_ frames: [CIImage], context: CIContext) -> CIImage {
        guard frames.count > 1 else { return frames.first ?? CIImage.empty() }
        let reference = frames[frames.count / 2]
        let extent = reference.extent
        let probeWidth: CGFloat = 512
        let scale = min(1, probeWidth / extent.width)
        guard let refSmall = smallImage(reference, scale: scale, context: context) else { return reference }

        var aligned: [CIImage] = []
        for (i, frame) in frames.enumerated() {
            if i == frames.count / 2 { aligned.append(reference); continue }
            guard let small = smallImage(frame, scale: scale, context: context),
                  let shift = translation(from: small, to: refSmall) else { continue }
            let full = CGAffineTransform(translationX: shift.dx / scale, y: shift.dy / scale)
            // Try both directions and keep the one that matches better, so a sign mix-up can't blur the stack.
            let a = frame.clampedToExtent().transformed(by: full).cropped(to: extent)
            let b = frame.clampedToExtent().transformed(by: full.inverted()).cropped(to: extent)
            let da = difference(a, reference, scale: scale, context: context)
            let db = difference(b, reference, scale: scale, context: context)
            let d0 = difference(frame, reference, scale: scale, context: context)
            let best = da <= db ? (a, da) : (b, db)
            // A frame that lines up worse than it started (someone walked through) is left out.
            if best.1 <= d0 * 1.05 + 0.002 { aligned.append(best.0) }
        }
        guard aligned.count > 1 else { return reference }
        var sum = aligned[0]
        for image in aligned.dropFirst() {
            let add = CIFilter.additionCompositing()
            add.inputImage = image
            add.backgroundImage = sum
            sum = add.outputImage ?? sum
        }
        let k = CGFloat(1) / CGFloat(aligned.count)
        let mean = CIFilter.colorMatrix()
        mean.inputImage = sum
        mean.rVector = CIVector(x: k, y: 0, z: 0, w: 0)
        mean.gVector = CIVector(x: 0, y: k, z: 0, w: 0)
        mean.bVector = CIVector(x: 0, y: 0, z: k, w: 0)
        mean.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return (mean.outputImage ?? reference).cropped(to: extent)
    }

    private static func smallImage(_ image: CIImage, scale: CGFloat, context: CIContext) -> CGImage? {
        let e = image.extent
        let small = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY).scaledBy(x: scale, y: scale))
        return context.createCGImage(small, from: CGRect(x: 0, y: 0, width: (e.width * scale).rounded(),
                                                         height: (e.height * scale).rounded()))
    }

    /// Shift that moves `floating` onto `reference`, in small image pixels.
    static func translation(from floating: CGImage, to reference: CGImage) -> CGVector? {
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: floating, options: [:])
        let handler = VNImageRequestHandler(cgImage: reference, options: [:])
        guard (try? handler.perform([request])) != nil,
              let result = request.results?.first as? VNImageTranslationAlignmentObservation else { return nil }
        let t = result.alignmentTransform
        return CGVector(dx: t.tx, dy: t.ty)
    }

    /// Mean absolute difference of two images in linear light, 0...1.
    static func difference(_ a: CIImage, _ b: CIImage, scale: CGFloat, context: CIContext) -> Double {
        let diff = CIFilter.differenceBlendMode()
        diff.inputImage = a
        diff.backgroundImage = b
        guard let d = diff.outputImage?.cropped(to: b.extent) else { return 1 }
        let avg = CIFilter.areaAverage()
        avg.inputImage = d
        avg.extent = b.extent
        guard let pixel = avg.outputImage else { return 1 }
        var rgba = [UInt8](repeating: 0, count: 4)
        context.render(pixel, toBitmap: &rgba, rowBytes: 4, bounds: CGRect(origin: pixel.extent.origin, size: CGSize(width: 1, height: 1)),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB))
        return (Double(rgba[0]) + Double(rgba[1]) + Double(rgba[2])) / 3 / 255
    }
}
