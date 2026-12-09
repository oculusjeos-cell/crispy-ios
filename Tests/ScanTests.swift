import CoreGraphics
import simd
import XCTest
@testable import Crispy

final class ScanTests: XCTestCase {
    /// Points on the outside of a box standing on the ground at y = 0.
    private func boxSurface(center: SIMD2<Float>, size: SIMD3<Float>, yaw: Float, step: Float = 0.01) -> [SIMD3<Float>] {
        let box = ScanBox(center: SIMD3(center.x, 0, center.y), size: size, yaw: yaw)
        var local: [SIMD3<Float>] = []
        let w = size.x / 2, d = size.z / 2
        var a: Float = -w
        while a <= w {
            var b: Float = 0.005
            while b <= size.y { local += [SIMD3(a, b, -d), SIMD3(a, b, d)]; b += step }
            var c: Float = -d
            while c <= d { local.append(SIMD3(a, size.y, c)); c += step }
            a += step
        }
        var c: Float = -d
        while c <= d {
            var b: Float = 0.005
            while b <= size.y { local += [SIMD3(-w, b, c), SIMD3(w, b, c)]; b += step }
            c += step
        }
        return local.map(box.world)
    }

    private func floor(radius: Float, step: Float = 0.03) -> [SIMD3<Float>] {
        var points: [SIMD3<Float>] = []
        var x = -radius
        while x <= radius {
            var z = -radius
            while z <= radius { points.append(SIMD3(x, 0, z)); z += step }
            x += step
        }
        return points
    }

    func testBoxFitFindsTappedObject() {
        let yaw: Float = .pi / 6
        let shoe = boxSurface(center: SIMD2(0.1, -0.2), size: SIMD3(0.32, 0.12, 0.14), yaw: yaw)
        let mug = boxSurface(center: SIMD2(0.9, 0.4), size: SIMD3(0.1, 0.1, 0.1), yaw: 0)
        let points = floor(radius: 1.5) + shoe + mug
        let hit = shoe[shoe.count / 2]
        let ground = BoxFitter.groundHeight(points: points, near: hit, radius: 0.8)
        XCTAssertEqual(ground, 0, accuracy: 0.001)
        let box = BoxFitter.fit(points: points, hit: hit, groundY: ground, mode: .object)
        XCTAssertEqual(box.center.x, 0.1, accuracy: 0.03)
        XCTAssertEqual(box.center.z, -0.2, accuracy: 0.03)
        XCTAssertEqual(box.center.y, 0, accuracy: 0.001)
        let footprint = [box.size.x, box.size.z].sorted()
        XCTAssertEqual(footprint[1], 0.32 + 0.05, accuracy: 0.04)
        XCTAssertEqual(footprint[0], 0.14 + 0.05, accuracy: 0.04)
        XCTAssertEqual(box.size.y, 0.12 + 0.025, accuracy: 0.03)
        // The mug next to it stays out.
        XCTAssertFalse(box.contains(SIMD3(0.9, 0.05, 0.4)))
        XCTAssertTrue(box.contains(SIMD3(0.1, 0.06, -0.2)))
    }

    func testBoxFitFallsBackOnEmptyFloor() {
        let box = BoxFitter.fit(points: floor(radius: 1), hit: SIMD3(0.2, 0, 0.2), groundY: 0, mode: .object)
        XCTAssertEqual(box.size, BoxFitter.limits(for: .object).fallback)
        XCTAssertEqual(box.center, SIMD3(0.2, 0, 0.2))
    }

    func testPickFindsFirstPointAlongRay() {
        let points: [SIMD3<Float>] = [SIMD3(0, 0, -2), SIMD3(0.001, 0, -1), SIMD3(0.5, 0, -0.5)]
        let hit = BoxFitter.pick(points: points, origin: .zero, direction: SIMD3(0, 0, -1))
        XCTAssertEqual(hit, SIMD3(0.001, 0, -1))
        XCTAssertNil(BoxFitter.pick(points: points, origin: .zero, direction: SIMD3(0, 1, 0)))
    }

    func testScanBoxGeometry() {
        let box = ScanBox(center: SIMD3(1, 0, 1), size: SIMD3(2, 1, 1), yaw: .pi / 2)
        // Turned a quarter, the long side runs along z.
        XCTAssertTrue(box.contains(SIMD3(1, 0.5, 1.9)))
        XCTAssertFalse(box.contains(SIMD3(1.9, 0.5, 1)))
        XCTAssertEqual(box.distance(to: SIMD3(1, 0.5, 1)), 0)
        XCTAssertEqual(box.distance(to: SIMD3(1, 2, 1)), 1, accuracy: 1e-5)
        let local = SIMD3<Float>(0.3, 0.2, -0.1)
        XCTAssertLessThan(simd_length(box.local(box.world(local)) - local), 1e-5)
        XCTAssertEqual(box.corners.count, 8)
    }

    private func camera(at position: SIMD3<Float>) -> ScanKeyframe {
        var transform = matrix_identity_float4x4
        transform.columns.3 = SIMD4(position, 1)
        let intrinsics = simd_float3x3(columns: (SIMD3(500, 0, 0), SIMD3(0, 500, 0), SIMD3(320, 240, 1)))
        return ScanKeyframe(file: "a.jpg", transform: transform, intrinsics: intrinsics, width: 640, height: 480)
    }

    func testKeyframeProjection() throws {
        let view = camera(at: SIMD3(0, 0, 1)).projector()
        let center = try XCTUnwrap(view.project(.zero))
        XCTAssertEqual(center.x, 320, accuracy: 1e-3)
        XCTAssertEqual(center.y, 240, accuracy: 1e-3)
        let right = try XCTUnwrap(view.project(SIMD3(0.1, 0, 0)))
        XCTAssertEqual(right.x, 370, accuracy: 1e-3)
        // Up in the world is up in the photo, which is a smaller pixel row.
        let up = try XCTUnwrap(view.project(SIMD3(0, 0.1, 0)))
        XCTAssertEqual(up.y, 190, accuracy: 1e-3)
        XCTAssertNil(view.project(SIMD3(0, 0, 2)))
        XCTAssertNil(view.project(SIMD3(5, 0, 0)))
        // Saved and loaded intact.
        let data = try JSONEncoder().encode(camera(at: SIMD3(1, 2, 3)))
        XCTAssertEqual(try JSONDecoder().decode(ScanKeyframe.self, from: data).position, SIMD3(1, 2, 3))
    }

    /// A grid of triangles on a plane, in world space.
    private func grid(origin: SIMD3<Float>, u: SIMD3<Float>, v: SIMD3<Float>, n: Int,
                      into positions: inout [SIMD3<Float>], indices: inout [UInt32]) {
        let base = UInt32(positions.count)
        for j in 0...n { for i in 0...n { positions.append(origin + u * Float(i) / Float(n) + v * Float(j) / Float(n)) } }
        let row = UInt32(n + 1)
        for j in 0..<UInt32(n) {
            for i in 0..<UInt32(n) {
                let a = base + j * row + i
                indices += [a, a + 1, a + row, a + 1, a + row + 1, a + row]
            }
        }
    }

    func testMeshCutterKeepsObjectAndDropsFloorAndScraps() {
        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        // Floor.
        grid(origin: SIMD3(-1, 0, -1), u: SIMD3(2, 0, 0), v: SIMD3(0, 0, 2), n: 20, into: &positions, indices: &indices)
        // A cube's four walls and lid, 20 cm.
        let s: Float = 0.2, h: Float = -0.1
        // Wound so faces point outward, like ARKit's mesh.
        grid(origin: SIMD3(h, 0, h), u: SIMD3(0, s, 0), v: SIMD3(s, 0, 0), n: 6, into: &positions, indices: &indices)
        grid(origin: SIMD3(h, 0, -h), u: SIMD3(s, 0, 0), v: SIMD3(0, s, 0), n: 6, into: &positions, indices: &indices)
        grid(origin: SIMD3(h, 0, h), u: SIMD3(0, 0, s), v: SIMD3(0, s, 0), n: 6, into: &positions, indices: &indices)
        grid(origin: SIMD3(-h, 0, h), u: SIMD3(0, s, 0), v: SIMD3(0, 0, s), n: 6, into: &positions, indices: &indices)
        grid(origin: SIMD3(h, s, h), u: SIMD3(0, 0, s), v: SIMD3(s, 0, 0), n: 6, into: &positions, indices: &indices)
        let cubeTriangles = 5 * 6 * 6 * 2
        // A floating speck inside the box.
        let speck = UInt32(positions.count)
        positions += [SIMD3(0.12, 0.25, 0.12), SIMD3(0.125, 0.25, 0.12), SIMD3(0.12, 0.255, 0.12)]
        indices += [speck, speck + 1, speck + 2]

        let box = ScanBox(center: .zero, size: SIMD3(0.3, 0.3, 0.3))
        let part = MeshCutter.cut(positions: positions, indices: indices, box: box, smoothing: 0)
        XCTAssertEqual(part.triangleCount, cubeTriangles)
        // Shared edges between walls are welded.
        XCTAssertLessThan(part.positions.count, 5 * 49)
        XCTAssertTrue(part.hasNormals)
        let bounds = CrispyModel(parts: [part]).bounds
        XCTAssertEqual(bounds.min.y, 0, accuracy: 1e-4)
        XCTAssertEqual(bounds.max.y, 0.2, accuracy: 1e-4)
        // Faces point out of the cube.
        let lid = part.positions.indices.filter { part.positions[$0].y > 0.199 && abs(part.positions[$0].x) < 0.05 && abs(part.positions[$0].z) < 0.05 }
        XCTAssertFalse(lid.isEmpty)
        for i in lid { XCTAssertGreaterThan(part.normals[i].y, 0.5) }

        // A mesh wound the other way is turned around.
        var flipped = indices
        var k = 0
        while k + 2 < flipped.count { flipped.swapAt(k + 1, k + 2); k += 3 }
        let turned = MeshCutter.cut(positions: positions, indices: flipped, box: box, smoothing: 0)
        let turnedLid = turned.positions.indices.filter { turned.positions[$0].y > 0.199 && abs(turned.positions[$0].x) < 0.05 && abs(turned.positions[$0].z) < 0.05 }
        XCTAssertFalse(turnedLid.isEmpty)
        for i in turnedLid { XCTAssertGreaterThan(turned.normals[i].y, 0.5) }

        // Smoothing keeps the size.
        let smooth = MeshCutter.cut(positions: positions, indices: indices, box: box)
        XCTAssertEqual(CrispyModel(parts: [smooth]).bounds.size.x, 0.2, accuracy: 0.03)
    }

    private func solid(_ r: UInt8, _ g: UInt8, _ b: UInt8, size: Int = 64) -> CGImage {
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return context.makeImage()!
    }

    func testAtlasBakePaintsFromPhotos() throws {
        // One triangle facing the camera at z = 1, one facing away.
        let part = MeshPart(name: "t", positions: [SIMD3(-0.1, -0.1, 0), SIMD3(0.1, -0.1, 0), SIMD3(0, 0.1, 0),
                                                    SIMD3(-0.1, -0.1, -0.05), SIMD3(0, 0.1, -0.05), SIMD3(0.1, -0.1, -0.05)],
                            indices: [0, 1, 2, 3, 4, 5])
        let layout = AtlasBaker.layout(triangles: part.triangleCount)
        let unwrapped = AtlasBaker.unwrap(part, layout: layout)
        XCTAssertEqual(unwrapped.positions.count, 6)
        XCTAssertTrue(unwrapped.hasUVs)
        XCTAssertTrue(unwrapped.uvs.allSatisfy { $0.x >= 0 && $0.x <= 1 && $0.y >= 0 && $0.y <= 1 })

        let views = [camera(at: SIMD3(0, 0, 1)).projector()]
        XCTAssertEqual(AtlasBaker.bestViews(unwrapped, toWorld: { $0 }, views: views), [0, -1])
        let image = try XCTUnwrap(AtlasBaker.bake(unwrapped, layout: layout, toWorld: { $0 }, views: views) { _ in
            TextureSampler(self.solid(220, 30, 30))
        })
        let sampler = try XCTUnwrap(TextureSampler(image))
        let front = (unwrapped.uvs[0] + unwrapped.uvs[1] + unwrapped.uvs[2]) / 3
        let back = (unwrapped.uvs[3] + unwrapped.uvs[4] + unwrapped.uvs[5]) / 3
        let painted = sampler.color(at: front)
        XCTAssertGreaterThan(painted.x, 0.8)
        XCTAssertLessThan(painted.y, 0.2)
        let unseen = sampler.color(at: back)
        XCTAssertEqual(unseen.x, unseen.y, accuracy: 0.02)
    }

    func testAtlasLayoutFitsManyTriangles() {
        let layout = AtlasBaker.layout(triangles: 60_000)
        XCTAssertGreaterThanOrEqual(layout.cell * layout.perRow, 1)
        XCTAssertLessThanOrEqual(layout.cell * layout.perRow, layout.atlasSize)
        XCTAssertGreaterThanOrEqual(layout.perRow * layout.perRow * 2, 60_000)
        let last = AtlasBaker.corners(triangle: 59_999, layout: layout)
        XCTAssertTrue(last.allSatisfy { $0.x < Float(layout.atlasSize) && $0.y < Float(layout.atlasSize) })
    }

    func testScanGuidePutsWorstProblemFirst() {
        var c = ScanConditions(lux: 900, gap: 0.5, boxOnScreen: true)
        XCTAssertEqual(ScanGuide.advise(c).level, .good)
        c.gap = 0.05
        XCTAssertEqual(ScanGuide.advise(c).text, "Step back a little")
        c.gap = 3
        XCTAssertEqual(ScanGuide.advise(c).text, "Move closer")
        c.boxOnScreen = false
        XCTAssertEqual(ScanGuide.advise(c).text, "Turn back toward the box")
        c.lux = 200
        XCTAssertEqual(ScanGuide.advise(c).level, .warn)
        XCTAssertTrue(ScanGuide.advise(c).text.contains("dark"))
        c.lux = 50
        XCTAssertEqual(ScanGuide.advise(c).level, .stop)
        c.speed = 2
        XCTAssertEqual(ScanGuide.advise(c).text, "Slow down")
        c.tracking = .starting
        XCTAssertEqual(ScanGuide.advise(c).text, "Move the phone slowly side to side")
        // A car is scanned from further away.
        let car = ScanConditions(lux: 900, gap: 2.5, boxOnScreen: true, mode: .car)
        XCTAssertEqual(ScanGuide.advise(car).level, .good)
    }

    func testLapsPerMode() {
        XCTAssertEqual(ScanLap.laps(for: .object).count, 2)
        XCTAssertEqual(ScanLap.laps(for: .car).count, 3)
        XCTAssertEqual(LengthText.short(0.254), "25 cm")
        XCTAssertEqual(LengthText.short(4.5), "4.50 m")
    }

    func testGravityInPhoneAxes() {
        // ARKit's camera frame upright is the phone held sideways, home side right: its right edge points up.
        let upright = ScanKeyframe.deviceGravity(cameraTransform: matrix_identity_float4x4)
        XCTAssertLessThan(simd_length(upright - SIMD3(-1, 0, 0)), 1e-5)
        // Turned a quarter around the lens axis: phone held upright in portrait, gravity down its long side.
        let portrait = simd_float4x4(simd_quatf(angle: -.pi / 2, axis: SIMD3(0, 0, 1)))
        XCTAssertLessThan(simd_length(ScanKeyframe.deviceGravity(cameraTransform: portrait) - SIMD3(0, -1, 0)), 1e-5)
        // Lying flat, camera pointing at the floor: gravity goes out the back of the phone.
        let down = simd_float4x4(simd_quatf(angle: -.pi / 2, axis: SIMD3(1, 0, 0)))
        XCTAssertLessThan(simd_length(ScanKeyframe.deviceGravity(cameraTransform: down) - SIMD3(0, 0, -1)), 1e-5)
    }

    func testConvexHull() {
        let hull = ConvexHull.of([SIMD2(0, 0), SIMD2(2, 0), SIMD2(1, 1), SIMD2(2, 2), SIMD2(0, 2), SIMD2(1, 0.5)])
        XCTAssertEqual(Set(hull.map { [$0.x, $0.y] }), Set([[0, 0], [2, 0], [2, 2], [0, 2]]))
    }

    func testMaskOutlineCoversBox() throws {
        let frame = camera(at: SIMD3(0, 0.1, 1))
        let box = ScanBox(center: SIMD3(0, 0, 0), size: SIMD3(0.2, 0.2, 0.2))
        let outline = try XCTUnwrap(frame.maskOutline(for: box))
        let projector = frame.projector()
        // Every corner of the box lands inside the padded outline.
        for corner in box.corners {
            let p = try XCTUnwrap(projector.project(corner))
            XCTAssertTrue(inside(p, outline))
        }
        XCTAssertFalse(inside(SIMD2(5, 5), outline))
        // A box behind the camera gives no mask.
        XCTAssertNil(frame.maskOutline(for: ScanBox(center: SIMD3(0, 0, 3), size: SIMD3(0.2, 0.2, 0.2))))
    }

    private func inside(_ p: SIMD2<Float>, _ polygon: [SIMD2<Float>]) -> Bool {
        var result = false
        var j = polygon.count - 1
        for i in polygon.indices {
            let a = polygon[i], b = polygon[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { result.toggle() }
            j = i
        }
        return result
    }

    func testCarBoxGrowsAwayFromPhoneAndTrimsAroundTap() {
        // LiDAR saw one side of a car: a 4.4 m by 1.4 m wall of points at z = 0.
        var side: [SIMD3<Float>] = []
        var x: Float = -2.2
        while x <= 2.2 {
            var y: Float = 0.1
            while y <= 1.4 { side.append(SIMD3(x, y, 0)); y += 0.05 }
            x += 0.05
        }
        let box = BoxFitter.fit(points: floor(radius: 4, step: 0.1) + side, hit: SIMD3(0, 0.8, 0), groundY: 0,
                                mode: .car, viewer: SIMD3(0, 1.4, 3))
        let footprint = [box.size.x, box.size.z].sorted()
        XCTAssertGreaterThanOrEqual(footprint[0], 1.6 - 1e-4)
        XCTAssertGreaterThanOrEqual(footprint[1], 4.4)
        XCTAssertLessThan(box.center.z, -0.5, "grows away from the phone")
        XCTAssertTrue(box.contains(SIMD3(0, 0.8, 0)))

        // Two cars parked nose to tail read as one 9 m blob; the box trims to one car around the tap.
        let wide = ScanBox(center: .zero, size: SIMD3(9, 1.4, 1.8))
        let trimmed = BoxFitter.carShaped(wide, hit: SIMD3(3, 0.8, 0), viewer: SIMD3(0, 1.4, 4))
        XCTAssertEqual(trimmed.size.x, 5.8, accuracy: 1e-4)
        XCTAssertTrue(trimmed.contains(SIMD3(3, 0.8, 0)))
        XCTAssertFalse(trimmed.contains(SIMD3(-3.5, 0.8, 0)))
    }
}
