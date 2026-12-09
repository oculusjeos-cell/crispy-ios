import CoreImage
import Metal
import XCTest
@testable import Crispy

final class SmartSceneTests: XCTestCase {
    private func signals(ev: Double, bright: Double, blue: Double, warm: Double, texture: Double = 0.05, hour: Int = 13)
        -> SceneSignals {
        SceneSignals(sceneEV: ev, topBrightness: bright, topBlue: blue, topWarm: warm, topTexture: texture, hour: hour)
    }

    func testClassifierScenes() {
        XCTAssertEqual(SceneClassifier.classify(signals(ev: 13, bright: 0.6, blue: 0.08, warm: -0.03)).scene, .daySky)
        XCTAssertEqual(SceneClassifier.classify(signals(ev: 10, bright: 0.5, blue: -0.04, warm: 0.1, texture: 0.08, hour: 18)).scene,
                       .goldenHour)
        XCTAssertEqual(SceneClassifier.classify(signals(ev: 0, bright: 0.05, blue: 0, warm: 0)).scene, .night)
        XCTAssertEqual(SceneClassifier.classify(signals(ev: 4, bright: 0.2, blue: 0, warm: 0.02)).scene, .lowLight)
        // Indoors under warm lights is not a sunset.
        XCTAssertEqual(SceneClassifier.classify(signals(ev: 7, bright: 0.4, blue: -0.03, warm: 0.06, texture: 0.15)).scene,
                       .general)
        // A bright white wall is not a sky without daylight.
        XCTAssertEqual(SceneClassifier.classify(signals(ev: 7.5, bright: 0.85, blue: 0, warm: 0)).scene, .general)
        // Vision's sunset label helps on its own.
        var labelled = signals(ev: 9.5, bright: 0.4, blue: 0, warm: 0.01, texture: 0.3)
        labelled.sunsetLabel = 0.8
        XCTAssertEqual(SceneClassifier.classify(labelled).scene, .goldenHour)
    }

    func testEVFormula() {
        // f/1.8, 1/1000 s, ISO 50: bright daylight.
        XCTAssertEqual(SceneSignals.ev(aperture: 1.8, seconds: 1.0 / 1000, iso: 50), 12.66, accuracy: 0.05)
        XCTAssertEqual(SceneSignals.ev(aperture: 1.8, seconds: 1.0 / 4, iso: 3200), -1.30, accuracy: 0.05)
    }

    func testStabilizerNeedsAStreak() {
        var s = SceneStabilizer()
        XCTAssertEqual(s.update(.daySky, confidence: 0.7), .general)
        XCTAssertEqual(s.update(.daySky, confidence: 0.7), .general)
        XCTAssertEqual(s.update(.daySky, confidence: 0.7), .daySky)
        // One stray frame doesn't flip it.
        XCTAssertEqual(s.update(.goldenHour, confidence: 0.7), .daySky)
        XCTAssertEqual(s.update(.daySky, confidence: 0.7), .daySky)
        // Low confidence counts as general.
        for _ in 0..<3 { _ = s.update(.night, confidence: 0.3) }
        XCTAssertEqual(s.current, .general)
        // Very confident changes need only two updates.
        _ = s.update(.night, confidence: 0.95)
        XCTAssertEqual(s.update(.night, confidence: 0.95), .night)
    }

    func testLabelMapping() {
        let scores = SceneLabels.scores([("sky", 0.6), ("sunset_sunrise", 0.4), ("night_sky", 0.2), ("dog", 0.9)])
        XCTAssertEqual(scores.sky, 0.6, accuracy: 1e-6)
        XCTAssertEqual(scores.sunset, 0.4, accuracy: 1e-6)
        XCTAssertEqual(scores.night, 0.2, accuracy: 1e-6)
    }

    /// Top half blue sky, bottom half textured ground with a blue car that isn't connected to the sky.
    private func skyPicture(width: Int, height: Int) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                if y < height / 2 {
                    px[i] = 90; px[i + 1] = 150; px[i + 2] = 230
                } else if y > height * 3 / 4, x > width / 3, x < width / 2 {
                    px[i] = 60; px[i + 1] = 110; px[i + 2] = 210
                } else {
                    let v: UInt8 = (x + y) % 2 == 0 ? 70 : 130
                    px[i] = v; px[i + 1] = v / 2 + 20; px[i + 2] = v / 3
                }
                px[i + 3] = 255
            }
        }
        return px
    }

    func testSkyMaskFindsConnectedSkyOnly() {
        let w = 64, h = 64
        let mask = SkyMask.compute(rgba: skyPicture(width: w, height: h), width: w, height: h, scene: .daySky)
        let top = (0..<(h / 2 - 1)).flatMap { y in (0..<w).map { mask[y * w + $0] } }
        XCTAssertGreaterThan(Double(top.filter { $0 == 255 }.count) / Double(top.count), 0.95)
        let car = mask[(h * 7 / 8) * w + w * 5 / 12]
        XCTAssertEqual(car, 0, "a blue car on the ground is not sky")
        let ground = (h / 2 + 1..<h).flatMap { y in (0..<w).map { mask[y * w + $0] } }
        XCTAssertTrue(ground.allSatisfy { $0 == 0 })
        // No sky at all gives an empty mask.
        let flat = [UInt8](repeating: 40, count: w * h * 4)
        XCTAssertFalse(SkyMask.compute(rgba: flat, width: w, height: h, scene: .daySky).contains(255))
    }

    func testSceneLookMaskIsUprightAndLooksChangeTheSky() throws {
        let w = 400, h = 300
        let px = skyPicture(width: w, height: h)
        let image = CIImage(bitmapData: Data(px), bytesPerRow: w * 4, size: CGSize(width: w, height: h), format: .RGBA8,
                            colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let context = RawDeveloper.sharedContext
        let mask = try XCTUnwrap(SceneLook.skyMask(for: image, scene: .daySky, context: context))
        // In Core Image the top of the picture is at high y.
        func value(_ img: CIImage, x: CGFloat, y: CGFloat) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: 4)
            context.render(img, toBitmap: &out, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return out
        }
        XCTAssertGreaterThan(value(mask, x: 200, y: 280)[0], 200, "sky at the top")
        XCTAssertLessThan(value(mask, x: 200, y: 20)[0], 50, "ground at the bottom")

        let styled = SceneLook.apply(.daySky, to: image, mono: false, context: context)
        XCTAssertEqual(styled.extent, image.extent)
        let before = value(image, x: 200, y: 280), after = value(styled, x: 200, y: 280)
        XCTAssertLessThan(Int(after[0]) + Int(after[1]), Int(before[0]) + Int(before[1]), "the sky gets a little deeper")
        XCTAssertEqual(SceneLook.apply(.general, to: image, mono: false, context: context).extent, image.extent)
        XCTAssertEqual(SceneLook.apply(.goldenHour, to: image, mono: false, context: context).extent, image.extent)
        XCTAssertEqual(SceneLook.apply(.night, to: image, mono: false, context: context).extent, image.extent)
    }

    func testSmartIsOnByDefault() {
        XCTAssertTrue(CameraSettings.best.smart)
        XCTAssertEqual(SmartScene.night.maxLift, 0.3)
    }

    /// A textured picture with noise, shifted by whole pixels.
    private func noisyFrame(width: Int, height: Int, shiftX: Int, shiftY: Int, seed: UInt64, noise: Bool = true) -> CIImage {
        var rng = seed
        func next() -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % 61) - 30
        }
        var px = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let sx = x - shiftX, sy = y - shiftY
                // Blocks and a gradient give the aligner something to lock on to.
                var v = ((sx / 23 + sy / 17) % 2 == 0 ? 60 : 170) + (sx * 40 / width)
                if (sx - 200) * (sx - 200) + (sy - 150) * (sy - 150) < 900 { v = 240 }
                v = min(255, max(0, v + (noise ? next() : 0)))
                let i = (y * width + x) * 4
                px[i] = UInt8(v); px[i + 1] = UInt8(v); px[i + 2] = UInt8(v)
            }
        }
        return CIImage(bitmapData: Data(px), bytesPerRow: width * 4, size: CGSize(width: width, height: height),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    func testNightStackAlignsAndCutsNoise() {
        let w = 400, h = 300
        let context = RawDeveloper.sharedContext
        let shifts = [(0, 0), (5, -3), (-4, 2), (3, 4), (-2, -5)]
        let frames = shifts.enumerated().map { i, s in noisyFrame(width: w, height: h, shiftX: s.0, shiftY: s.1, seed: UInt64(i + 1)) }
        let stacked = NightStacker.stack(frames, context: context)
        XCTAssertEqual(stacked.extent, frames[2].extent)
        // The middle frame (shift -4, 2) is the reference. Compare with a clean copy at that spot, ignoring edges.
        let inner = CGRect(x: 20, y: 20, width: w - 40, height: h - 40)
        let truth = noisyFrame(width: w, height: h, shiftX: -4, shiftY: 2, seed: 0, noise: false).cropped(to: inner)
        let single = NightStacker.difference(frames[2].cropped(to: inner), truth, scale: 1, context: context)
        let afterStack = NightStacker.difference(stacked.cropped(to: inner), truth, scale: 1, context: context)
        XCTAssertLessThan(afterStack, single * 0.8, "stacked frames line up and noise drops (single \(single), stacked \(afterStack))")
        XCTAssertEqual(NightStacker.frameCount(sensorRAW: true), 8)
    }

    func testLookStrengthAndStyle() {
        var s = CameraSettings()
        XCTAssertEqual(s.lookIntensity, 0.8, accuracy: 1e-6)
        s.enhanced = false
        XCTAssertLessThan(s.lookIntensity, 0.5)
        s.strength = 0
        XCTAssertEqual(s.lookIntensity, 0)
    }

    func testPreviewAndStrengthKeepTheFrame() {
        let w = 120, h = 90
        let image = CIImage(bitmapData: Data(skyPicture(width: w, height: h)), bytesPerRow: w * 4,
                            size: CGSize(width: w, height: h), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        for scene in SmartScene.allCases {
            XCTAssertEqual(SceneLook.preview(scene, to: image, intensity: 0.8, enhanced: true).extent, image.extent)
        }
        // Strength 0 leaves the picture alone.
        XCTAssertTrue(SceneLook.apply(.daySky, to: image, mono: false, context: RawDeveloper.sharedContext, intensity: 0) === image)
        XCTAssertTrue(SceneLook.preview(.goldenHour, to: image, intensity: 0, enhanced: true) === image)
        // Natural general scenes are untouched; Enhanced ones get a little pop.
        XCTAssertTrue(SceneLook.apply(.general, to: image, mono: false, context: RawDeveloper.sharedContext, enhanced: false) === image)
    }

    func testLiveLookRendersUpright() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal here") }
        let w = 8, h = 8
        // Top half red, bottom half blue (first bitmap row is the top).
        var px = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4
            if y < h / 2 { px[i] = 255; px[i + 1] = 0; px[i + 2] = 0 } else { px[i] = 0; px[i + 1] = 0; px[i + 2] = 255 }
        } }
        let image = CIImage(bitmapData: Data(px), bytesPerRow: w * 4, size: CGSize(width: w, height: h), format: .RGBA8,
                            colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderWrite, .shaderRead, .renderTarget]
        desc.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let context = CIContext(mtlDevice: device)
        let task = try XCTUnwrap(LiveLookView.render(image, context: context, texture: texture, commandBuffer: nil))
        _ = try task.waitUntilCompleted()
        var row0 = [UInt8](repeating: 0, count: w * 4)
        texture.getBytes(&row0, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, 1), mipmapLevel: 0)
        // BGRA: the first texture row (top of the screen) must be red.
        XCTAssertGreaterThan(row0[2], 200, "top row red, got \(Array(row0.prefix(4)))")
        XCTAssertLessThan(row0[0], 60)
        let fill = LiveLookView.aspectFill(image, into: CGSize(width: 16, height: 32))
        XCTAssertEqual(fill.extent, CGRect(x: 0, y: 0, width: 16, height: 32))
    }
}
