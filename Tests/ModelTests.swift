import CoreGraphics
import SceneKit
import XCTest
@testable import Crispy

final class ModelTests: XCTestCase {
    // MARK: Zip and USDZ

    func testZipRoundTripAndAlignment() {
        var zip = ZipWriter()
        zip.add(name: "a.usda", contents: Data("hello".utf8))
        zip.add(name: "textures/b.png", contents: Data(repeating: 7, count: 1000))
        let data = zip.finished()
        let entries = ZipReader.entries(data)
        XCTAssertEqual(entries["a.usda"], Data("hello".utf8))
        XCTAssertEqual(entries["textures/b.png"]?.count, 1000)
        // Every file's data starts on a 64 byte boundary.
        let bytes = [UInt8](data)
        var offset = 0
        while offset + 30 <= bytes.count, bytes[offset] == 0x50, bytes[offset + 1] == 0x4B, bytes[offset + 2] == 3 {
            let nameLength = Int(bytes[offset + 26]) | Int(bytes[offset + 27]) << 8
            let extraLength = Int(bytes[offset + 28]) | Int(bytes[offset + 29]) << 8
            let size = Int(bytes[offset + 18]) | Int(bytes[offset + 19]) << 8 | Int(bytes[offset + 20]) << 16
            let start = offset + 30 + nameLength + extraLength
            XCTAssertEqual(start % 64, 0)
            offset = start + size
        }
    }

    func testCRC32KnownValue() {
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF43926)
    }

    func testUSDZRoundTripKeepsGeometryAndUVs() throws {
        let model = SampleModels.coupe()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("roundtrip-\(UUID()).usdz")
        try USDZWriter.data(for: model).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let loaded = try MeshImporter.load(usdz: url)
        XCTAssertEqual(loaded.triangleCount, model.triangleCount)
        XCTAssertEqual(loaded.bounds.size.x, model.bounds.size.x, accuracy: 0.001)
        XCTAssertEqual(loaded.bounds.size.y, model.bounds.size.y, accuracy: 0.001)
        XCTAssertEqual(loaded.bounds.size.z, model.bounds.size.z, accuracy: 0.001)
        let textured = try XCTUnwrap(loaded.parts.first { $0.texture != nil })
        XCTAssertTrue(textured.hasUVs)
        // A body vertex keeps its texture coordinate (USD convention, no flip).
        let original = model.parts[0]
        let probe = original.positions[2]
        let expected = original.uvs[2]
        let index = try XCTUnwrap(textured.positions.firstIndex { simd_distance($0, probe) < 1e-4 && textured.uvs.count > 0 })
        let candidates = textured.positions.indices.filter { simd_distance(textured.positions[$0], probe) < 1e-4 }
        XCTAssertTrue(candidates.contains { simd_distance(textured.uvs[$0], expected) < 1e-4 },
                      "uv at \(index) was \(textured.uvs[index]), expected \(expected)")
    }

    func testBaseColorTexturePicksTex0() throws {
        let image = try XCTUnwrap(SampleModels.paintTexture(size: 8))
        let png = try XCTUnwrap(ImageCoding.png(image))
        let archive = ["0/baked_mesh_norm0.png": png + Data(count: 100), "0/baked_mesh_tex0.png": png,
                       "0/baked_mesh_ao0.png": png]
        XCTAssertNotNil(MeshImporter.baseColorTexture(in: archive))
        XCTAssertNil(MeshImporter.baseColorTexture(in: ["0/x_norm0.png": png]))
    }

    // MARK: GLB and STL

    func testGLBStructure() throws {
        let data = try GLBWriter.data(for: SampleModels.coupe())
        func u32(_ o: Int) -> UInt32 { data.subdata(in: o..<o + 4).withUnsafeBytes { $0.load(as: UInt32.self) } }
        XCTAssertEqual(u32(0), 0x46546C67)
        XCTAssertEqual(u32(4), 2)
        XCTAssertEqual(Int(u32(8)), data.count)
        let jsonLength = Int(u32(12))
        XCTAssertEqual(u32(16), 0x4E4F534A)
        XCTAssertEqual(jsonLength % 4, 0)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data.subdata(in: 20..<20 + jsonLength)) as? [String: Any])
        let meshes = try XCTUnwrap(json["meshes"] as? [[String: Any]])
        let primitives = try XCTUnwrap(meshes.first?["primitives"] as? [[String: Any]])
        XCTAssertEqual(primitives.count, 2)
        XCTAssertEqual((json["images"] as? [Any])?.count, 1)
        let binLength = Int(u32(20 + jsonLength))
        XCTAssertEqual(u32(24 + jsonLength), 0x004E4942)
        XCTAssertEqual(20 + jsonLength + 8 + binLength, data.count)
        let buffers = try XCTUnwrap(json["buffers"] as? [[String: Any]])
        XCTAssertEqual(buffers.first?["byteLength"] as? Int, binLength)
    }

    func testSTLSize() {
        let model = SampleModels.coupe()
        let data = STLWriter.data(for: model)
        XCTAssertEqual(data.count, 84 + 50 * model.triangleCount)
    }

    // MARK: Mesh operations

    func testGroundedCentersOnOrigin() {
        var model = SampleModels.coupe()
        model.parts = model.parts.map { part in
            var p = part
            p.positions = part.positions.map { $0 + SIMD3(5, 3, -2) }
            return p
        }
        let b = MeshOps.grounded(model).bounds
        XCTAssertEqual(b.min.y, 0, accuracy: 1e-5)
        XCTAssertEqual(b.center.x, 0, accuracy: 1e-5)
        XCTAssertEqual(b.center.z, 0, accuracy: 1e-5)
    }

    func testYawScaleAndCrop() {
        let base = MeshOps.grounded(SampleModels.coupe())
        let size = base.bounds.size

        var edits = ScanEdits()
        edits.yawDegrees = 90
        var b = CrispyModel(parts: EditPipeline.shaped(base, edits: edits).parts).bounds
        XCTAssertEqual(b.size.x, size.z, accuracy: 0.01)
        XCTAssertEqual(b.size.z, size.x, accuracy: 0.01)

        edits = ScanEdits()
        edits.scale = 0.5
        b = CrispyModel(parts: EditPipeline.shaped(base, edits: edits).parts).bounds
        XCTAssertEqual(b.size.z, size.z * 0.5, accuracy: 0.001)
        XCTAssertEqual(b.min.y, 0, accuracy: 1e-5)

        edits = ScanEdits()
        edits.crop.lower.y = 0.5
        let cropped = CrispyModel(parts: EditPipeline.shaped(base, edits: edits).parts)
        XCTAssertLessThan(cropped.triangleCount, base.triangleCount)
        XCTAssertEqual(cropped.bounds.min.y, 0, accuracy: 1e-5, "cut models stand on the ground again")
    }

    func testEditFrameInverts() {
        let frame = EditFrame(rotation: MeshOps.rotationY(degrees: 37), offset: SIMD3(0.2, -0.1, 0.4), scale: 2.5)
        let p = SIMD3<Float>(0.3, 1.2, -0.7)
        XCTAssertLessThan(simd_distance(frame.invert(frame.apply(p)), p), 1e-5)
    }

    func testLowPolyMeetsBudgetAndKeepsColor() {
        let model = SampleModels.coupe()
        let low = MeshOps.lowPoly(model, targetTriangles: 60)
        XCTAssertGreaterThan(low.triangleCount, 0)
        XCTAssertLessThanOrEqual(low.triangleCount, 60)
        XCTAssertTrue(low.hasColors)
        XCTAssertTrue(low.hasNormals)
        let red = low.colors.map { $0.x }.max() ?? 0
        XCTAssertGreaterThan(red, 0.2, "body color comes from the texture")
    }

    func testRedlineExportIsGroundedAndSmall() throws {
        var big = SampleModels.coupe()
        big.parts = big.parts.map { part in
            var p = part
            p.positions = part.positions.map { $0 + SIMD3(1, 2, 3) }
            return p
        }
        let redline = Exporter.redlineModel(big)
        XCTAssertEqual(redline.parts.count, 1)
        XCTAssertLessThanOrEqual(redline.triangleCount, Exporter.redlineTriangles)
        XCTAssertEqual(redline.bounds.min.y, 0, accuracy: 1e-4)
        XCTAssertEqual(redline.bounds.center.z, 0, accuracy: 0.05)
    }

    // MARK: Paint

    func testPaintRecolorsTexture() throws {
        let texture = try XCTUnwrap(SampleModels.paintTexture(size: 64))
        let painted = try XCTUnwrap(TextureBaker.painted(texture, hex: "#1E5BFF", detail: 0))
        let sampler = try XCTUnwrap(TextureSampler(painted))
        let c = sampler.color(at: SIMD2(0.1, 0.5))
        XCTAssertGreaterThan(c.z, c.x + 0.3, "flat paint is blue")
    }

    func testChromeAndCarbon() {
        let body = SampleModels.coupe().parts[0]
        let chrome = TextureBaker.styled(body, paint: nil, finish: .chrome)
        XCTAssertNil(chrome.texture)
        XCTAssertEqual(chrome.material.metallic, 1)
        let carbon = TextureBaker.styled(body, paint: nil, finish: .carbon)
        XCTAssertNotNil(carbon.texture)
        XCTAssertEqual(carbon.material.roughness, Finish.carbon.roughness)
    }

    @MainActor
    func testLabelsArePlacedOnModel() throws {
        let item = LabelItem(kind: .text, text: "M3", position: SIMD3(0, 0.5, 2.2), normal: SIMD3(0, 0, 1), size: 0.2)
        let part = try XCTUnwrap(LabelGeometry.placed(item, frame: .identity))
        let b = CrispyModel(parts: [part]).bounds
        XCTAssertEqual(b.size.y, 0.2, accuracy: 0.02)
        XCTAssertEqual(b.center.y, 0.5, accuracy: 0.02)
        let sticker = LabelItem(kind: .sticker, text: "🔥", position: .zero, normal: SIMD3(0, 1, 0), size: 0.1)
        let stickerPart = try XCTUnwrap(LabelGeometry.placed(sticker, frame: .identity))
        XCTAssertNotNil(stickerPart.texture)
        XCTAssertTrue(stickerPart.material.usesAlpha)
    }

    // MARK: Viewport

    /// A quad whose top vertices have v = 1 must show the top of the texture (red) at the top of the screen.
    func testSceneKitTextureOrientation() throws {
        let size = 64
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // CGContext's origin is the bottom left: fill the top half red and the bottom half blue.
        ctx.setFillColor(CGColor(colorSpace: space, components: [0, 0, 1, 1])!)
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size / 2))
        ctx.setFillColor(CGColor(colorSpace: space, components: [1, 0, 0, 1])!)
        ctx.fill(CGRect(x: 0, y: size / 2, width: size, height: size / 2))
        let image = try XCTUnwrap(ctx.makeImage())
        // Sanity check of the sampler's convention: v = 0.9 is near the top of the image.
        XCTAssertGreaterThan(try XCTUnwrap(TextureSampler(image)).color(at: SIMD2(0.5, 0.9)).x, 0.9)

        var quad = MeshPart(name: "quad", positions: [SIMD3(-1, -1, 0), SIMD3(1, -1, 0), SIMD3(1, 1, 0), SIMD3(-1, 1, 0)],
                            normals: Array(repeating: SIMD3(0, 0, 1), count: 4),
                            uvs: [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)], indices: [0, 1, 2, 0, 2, 3])
        quad.texture = image
        let geometry = SceneBuilder.geometry(for: quad)
        geometry.firstMaterial?.lightingModel = .constant
        let scene = SCNScene()
        scene.rootNode.addChildNode(SCNNode(geometry: geometry))
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = 1
        camera.position = SCNVector3(0, 0, 5)
        scene.rootNode.addChildNode(camera)
        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        let shot = renderer.snapshot(atTime: 0, with: CGSize(width: 64, height: 64), antialiasingMode: .none)
        let cg = try XCTUnwrap(shot.cgImage)
        let sampler = try XCTUnwrap(TextureSampler(cg))
        let top = sampler.color(at: SIMD2(0.5, 0.8))
        let bottom = sampler.color(at: SIMD2(0.5, 0.2))
        XCTAssertGreaterThan(top.x, top.z, "top of the quad shows red, got \(top)")
        XCTAssertGreaterThan(bottom.z, bottom.x, "bottom of the quad shows blue, got \(bottom)")
    }

    // MARK: Camera helpers

    func testCoverageRing() {
        var ring = CoverageRing(count: 36)
        XCTAssertEqual(ring.fraction, 0)
        ring.mark(azimuth: 0)
        XCTAssertEqual(ring.fraction, 3.0 / 36, accuracy: 1e-9)
        ring.mark(azimuth: -0.01)
        XCTAssertTrue(ring.bins[35])
        for i in 0..<36 { ring.mark(azimuth: Double(i) / 36 * 2 * .pi) }
        XCTAssertTrue(ring.isComplete)
        ring.reset()
        XCTAssertEqual(ring.fraction, 0)
    }

    func testExposureFormatting() {
        XCTAssertEqual(ExposureFormat.shutter(1.0 / 250), "1/250")
        XCTAssertEqual(ExposureFormat.shutter(2), "2s")
        XCTAssertEqual(ExposureFormat.bias(0), "±0")
        XCTAssertEqual(ExposureFormat.bias(0.7), "+0.7")
    }

    func testHistogramNormalizes() {
        let bins = Histogram.normalized([0, 4, 16])
        XCTAssertEqual(bins, [0, 0.5, 1])
    }

    func testAutoExposureLiftsDarkShotsOnly() {
        XCTAssertEqual(RawDeveloper.exposureLift(meanBrightness: 0.5), 0, "bright shots are left alone")
        XCTAssertEqual(RawDeveloper.exposureLift(meanBrightness: 0.001), 0, "black frames are left alone")
        let dim = RawDeveloper.exposureLift(meanBrightness: 0.25)
        XCTAssertGreaterThan(dim, 0.5)
        XCTAssertLessThanOrEqual(dim, 0.7)
        XCTAssertLessThan(RawDeveloper.exposureLift(meanBrightness: 0.38), dim)
        XCTAssertEqual(RawDeveloper.exposureLift(meanBrightness: 0.05), 0.7, accuracy: 1e-6, "lift is capped")
        // Looks start from Apple's rendering: no look cuts its shadow lift or tone mapping hard.
        for look in Look.allCases {
            XCTAssertGreaterThanOrEqual(look.recipe.shadowBoost, 0.85)
            XCTAssertGreaterThanOrEqual(look.recipe.localToneMap, 0.8)
        }
    }

    func testLooksDiffer() {
        XCTAssertEqual(Set(Look.allCases.map { "\($0.recipe)" }).count, Look.allCases.count)
        XCTAssertEqual(Look.mono.recipe.saturation, 0)
    }

    func testBestQualityDefaults() {
        let best = CameraSettings.best
        XCTAssertEqual(best.format, .crispy)
        XCTAssertEqual(best.megapixels, 0, "largest size by default")
        XCTAssertEqual(best.processing, .quality)
        XCTAssertEqual(best.videoResolution, .uhd4K)
        XCTAssertEqual(best.videoColor, .hdr)
        XCTAssertEqual(best.flash, .off)
    }

    func testSettingsSurviveOldAndPartialData() throws {
        let suite = "crispy-tests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "camera.pureSensor")
        defaults.set(true, forKey: "camera.keepRAW")
        let migrated = CameraSettings.load(defaults)
        XCTAssertEqual(migrated.format, .bayerRAW)
        XCTAssertTrue(migrated.keepRAW)

        var changed = CameraSettings()
        changed.frameRate = 60
        changed.codec = .proRes
        changed.save(defaults)
        XCTAssertEqual(CameraSettings.load(defaults), changed)

        let partial = #"{"frameRate":24,"format":"somethingNew"}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(CameraSettings.self, from: partial)
        XCTAssertEqual(decoded.frameRate, 24)
        XCTAssertEqual(decoded.format, .crispy, "unknown values fall back to the default")
    }

    func testFormatPickerPrefersExactSizeRateAndColor() {
        let formats = [
            FormatSpec(width: 1920, height: 1080, maxFrameRate: 240, supportsHDR: false, supportsLog: false, isBinned: true),
            FormatSpec(width: 3840, height: 2160, maxFrameRate: 30, supportsHDR: false, supportsLog: false),
            FormatSpec(width: 3840, height: 2160, maxFrameRate: 60, supportsHDR: true, supportsLog: true),
            FormatSpec(width: 4032, height: 3024, maxFrameRate: 30, supportsHDR: false, supportsLog: false),
        ]
        XCTAssertEqual(FormatPicker.pick(formats, resolution: .uhd4K, frameRate: 30, color: .hdr), 2)
        XCTAssertEqual(FormatPicker.pick(formats, resolution: .uhd4K, frameRate: 30, color: .sdr), 1)
        XCTAssertEqual(FormatPicker.pick(formats, resolution: .uhd4K, frameRate: 60, color: .sdr), 2)
        XCTAssertEqual(FormatPicker.pick(formats, resolution: .hd1080, frameRate: 240, color: .sdr), 0)
        XCTAssertNil(FormatPicker.pick([formats[3]], resolution: .uhd4K, frameRate: 30, color: .sdr), "4:3 never stands in for 16:9")
        XCTAssertEqual(FormatPicker.frameRates(formats, resolution: .uhd4K), [24, 25, 30, 60])
        XCTAssertEqual(FormatPicker.frameRates(formats, resolution: .hd1080).last, 240)
    }

    func testExposureDragAndZoomMath() {
        XCTAssertEqual(ExposureMath.bias(start: 0, dragY: -100, range: -2...2), 1, accuracy: 1e-6)
        XCTAssertEqual(ExposureMath.bias(start: 0, dragY: 900, range: -2...2), -2)
        XCTAssertEqual(ExposureMath.zoom(start: 2, scale: 1.5, range: 1...10), 3)
        XCTAssertEqual(ExposureMath.zoom(start: 2, scale: 20, range: 1...10), 10)
        XCTAssertEqual(ExposureMath.megapixels(width: 8064, height: 6048), 48)
        XCTAssertEqual(ExposureMath.megapixels(width: 4032, height: 3024), 12)
        XCTAssertEqual(DurationFormat.clock(75), "01:15")
        XCTAssertEqual(DurationFormat.clock(3725), "1:02:05")
    }

    func testPeakingAndZebras() {
        // Left half dark, right half white: one hard vertical edge, and blown highlights on the right.
        let width = 60, height = 30
        var luma = [UInt8](repeating: 20, count: width * height)
        for y in 0..<height { for x in 31..<width { luma[y * width + x] = 255 } }
        luma.withUnsafeBufferPointer { buffer in
            let peaks = FrameOverlay.marks(luma: buffer, width: width, height: height, rowBytes: width, peaking: true, zebras: false)
            let lit = stride(from: 3, to: peaks.pixels.count, by: 4).filter { peaks.pixels[$0] > 0 }.count
            XCTAssertGreaterThan(lit, 0, "the edge glows")
            XCTAssertLessThan(lit, peaks.width * peaks.height / 4, "flat areas stay clear")

            let zebras = FrameOverlay.marks(luma: buffer, width: width, height: height, rowBytes: width, peaking: false, zebras: true)
            let leftLit = (0..<zebras.height).flatMap { y in (0..<zebras.width / 3).map { x in zebras.pixels[(y * zebras.width + x) * 4 + 3] } }
            XCTAssertTrue(leftLit.allSatisfy { $0 == 0 }, "no stripes on the dark side")
            XCTAssertTrue(zebras.pixels.contains(255), "stripes on the blown side")
            XCTAssertNotNil(FrameOverlay.render(luma: buffer, width: width, height: height, rowBytes: width, peaking: true, zebras: true))
        }
    }

    func testLengthFormatMeters() {
        XCTAssertFalse(LengthFormat.string(4.4).isEmpty)
    }

    @MainActor
    func testStoreHasSample() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID())")
        let store = ScanStore(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try XCTUnwrap(store.scans.first { $0.isSample })
        XCTAssertEqual(try store.baseModel(for: sample).triangleCount, SampleModels.coupe().triangleCount)
        var scan = store.newScan(mode: .car)
        scan.status = .ready
        store.save(scan)
        let reopened = ScanStore(root: root)
        XCTAssertTrue(reopened.scans.contains { $0.id == scan.id })
        reopened.delete(scan)
        XCTAssertFalse(reopened.scans.contains { $0.id == scan.id })
    }
}
