import simd
import XCTest
@testable import Crispy

final class EditingTests: XCTestCase {
    /// A closed ball with shared vertices: an octahedron split `levels` times and pushed onto a sphere.
    private func ball(levels: Int = 3, radius: Float = 0.5) -> CrispyModel {
        var part = MeshPart(name: "ball",
                            positions: [SIMD3(1, 0, 0), SIMD3(-1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, -1, 0), SIMD3(0, 0, 1), SIMD3(0, 0, -1)],
                            indices: [0, 2, 4, 4, 2, 1, 1, 2, 5, 5, 2, 0, 4, 3, 0, 1, 3, 4, 5, 3, 1, 0, 3, 5])
        var model = CrispyModel(parts: [part])
        for _ in 0..<levels { model = MeshTools.subdivide(model) }
        part = model.parts[0]
        part.positions = part.positions.map { simd_normalize($0) * radius + SIMD3(0, radius, 0) }
        part.recomputeNormals()
        return CrispyModel(parts: [part])
    }

    private func body() -> CrispyModel { CrispyModel(parts: [SampleModels.coupe().parts[0]]) }

    func testWeldJoinsSeamCopies() {
        let model = body()
        XCTAssertEqual(model.vertexCount, 48)
        let mesh = WeldedMesh(model)
        XCTAssertEqual(mesh.count, 16, "two boxes, eight corners each")
        XCTAssertEqual(mesh.boundaryLoops().count, 0, "closed boxes have no holes once welded")
    }

    func testSculptKeepsSeamsClosed() {
        var model = MeshTools.subdivide(MeshTools.subdivide(body()))
        let before = WeldedMesh(model).count
        let engine = SculptEngine(model: model)
        let corner = SIMD3<Float>(0.9, 0.82, 2.2)
        for brush in [SculptBrush.inflate, .draw, .smooth, .flatten, .pinch] {
            engine.dab(center: corner, radius: 0.6, brush: brush, strength: 0.8, invert: false)
        }
        engine.beginGrab(centers: [corner], radius: 0.5)
        engine.moveGrab(deltas: [SIMD3(0.1, 0.2, 0)])
        engine.endGrab()
        XCTAssertTrue(engine.hasTouched)
        engine.refreshNormals()
        engine.mesh.write(to: &model, normals: engine.currentNormals())
        XCTAssertNotEqual(model.bounds, body().bounds, "the brushes moved the surface")
        XCTAssertEqual(WeldedMesh(model).count, before, "every seam copy moved together")
        XCTAssertEqual(WeldedMesh(model).boundaryLoops().count, 0)
    }

    func testRemoveLooseBits() {
        var model = ball()
        let speck = MeshPart(name: "speck", positions: [SIMD3(3, 0, 0), SIMD3(3.01, 0, 0), SIMD3(3, 0.01, 0)], indices: [0, 1, 2])
        model.parts.append(speck)
        let result = MeshTools.removeLooseBits(model)
        XCTAssertEqual(result.removed, 1)
        XCTAssertEqual(result.model.triangleCount, ball().triangleCount)
    }

    func testFillHoles() {
        let model = ball(levels: 2)
        // Open a hole by deleting the triangles around the top.
        let top = Set((0..<model.triangleCount).filter { t in
            let p = model.parts[0]
            let c = (p.positions[Int(p.indices[t * 3])] + p.positions[Int(p.indices[t * 3 + 1])] + p.positions[Int(p.indices[t * 3 + 2])]) / 3
            return c.y > 0.95
        })
        XCTAssertFalse(top.isEmpty)
        let open = MeshTools.deleteTriangles(model, top)
        XCTAssertEqual(WeldedMesh(open).boundaryLoops().count, 1)
        let result = MeshTools.fillHoles(open)
        XCTAssertEqual(result.filled, 1)
        XCTAssertEqual(WeldedMesh(result.model).boundaryLoops().count, 0)
    }

    func testSimplifyKeepsShape() {
        let model = ball(levels: 4)
        let out = MeshTools.simplify(model, ratio: 0.25)
        XCTAssertLessThanOrEqual(out.triangleCount, model.triangleCount / 3)
        XCTAssertGreaterThan(out.triangleCount, 20)
        XCTAssertEqual(WeldedMesh(out).boundaryLoops().count, 0, "no holes torn")
        XCTAssertLessThan(simd_distance(out.bounds.size, model.bounds.size), 0.1)
    }

    func testSimplifyLeavesSeamsAlone() {
        let model = MeshTools.subdivide(MeshTools.subdivide(body()))
        let out = MeshTools.simplify(model, ratio: 0.3)
        XCTAssertLessThan(out.triangleCount, model.triangleCount)
        XCTAssertEqual(WeldedMesh(out).boundaryLoops().count, 0)
        XCTAssertEqual(out.bounds, model.bounds)
    }

    func testSubdivideQuadruples() {
        let model = body()
        XCTAssertEqual(MeshTools.subdivide(model).triangleCount, model.triangleCount * 4)
        XCTAssertEqual(MeshTools.subdivide(model, only: [0, 1]).triangleCount, model.triangleCount + 6)
    }

    func testSmoothRoundsWithoutShrinking() {
        let model = MeshTools.subdivide(MeshTools.subdivide(body()))
        let out = MeshTools.smooth(model, iterations: 3)
        XCTAssertNotEqual(out.bounds, model.bounds)
        XCTAssertGreaterThan(out.bounds.size.z, model.bounds.size.z * 0.85)
    }

    func testFlipAndSymmetrize() {
        var model = ball()
        model.parts[0].positions = model.parts[0].positions.map { p in p.x > 0 ? p + SIMD3(p.x * 0.5, 0, 0) : p }
        let frame = EditPipeline.shaped(model, edits: ScanEdits()).frame
        let twice = MeshTools.flip(MeshTools.flip(model, frame: frame), frame: frame)
        for (a, b) in zip(twice.parts[0].positions, model.parts[0].positions) { XCTAssertLessThan(simd_distance(a, b), 1e-4) }

        let even = MeshTools.symmetrize(model, frame: frame, keepRight: true)
        let shown = CrispyModel(parts: EditPipeline.shaped(even, edits: ScanEdits()).parts).bounds
        XCTAssertEqual(shown.min.x, -shown.max.x, accuracy: 1e-3)
        XCTAssertEqual(WeldedMesh(even).boundaryLoops().count, 0, "halves meet without a gap")
    }

    func testDeleteAndKeep() {
        let model = body()
        XCTAssertEqual(MeshTools.deleteTriangles(model, [0, 1, 2]).triangleCount, model.triangleCount - 3)
        XCTAssertEqual(MeshTools.keepOnly(model, [0, 1, 2]).triangleCount, 3)
    }

    func testMeshFileRoundTrip() throws {
        let original = SampleModels.coupe()
        var edited = MeshTools.subdivide(original)
        edited.parts[0].material.roughness = 0.2
        let back = try MeshFile.model(from: MeshFile.data(for: edited), original: original)
        XCTAssertEqual(back.parts.count, edited.parts.count)
        XCTAssertEqual(back.triangleCount, edited.triangleCount)
        XCTAssertEqual(back.parts[0].positions, edited.parts[0].positions)
        XCTAssertEqual(back.parts[0].uvs, edited.parts[0].uvs)
        XCTAssertEqual(back.parts[0].material, edited.parts[0].material)
        XCTAssertNotNil(back.parts[0].texture, "texture comes from the original scan")
        XCTAssertThrowsError(try MeshFile.model(from: Data([1, 2, 3]), original: original))
    }

    func testOldEditsStillDecode() throws {
        let json = #"{"finish":"gloss","scale":0.5,"yawDegrees":90,"crop":{"lower":[0,0,0],"upper":[1,1,1]},"labels":[]}"#
        let edits = try JSONDecoder().decode(ScanEdits.self, from: Data(json.utf8))
        XCTAssertEqual(edits.finish, .gloss)
        XCTAssertEqual(edits.scale, 0.5)
        XCTAssertEqual(edits.stretch, SIMD3(1, 1, 1))
        XCTAssertEqual(edits.geometryRevision, 0)
        var changed = edits
        changed.stretch = SIMD3(1, 2, 1)
        changed.tiltRotation = simd_quatf(angle: 0.3, axis: SIMD3(1, 0, 0))
        let again = try JSONDecoder().decode(ScanEdits.self, from: JSONEncoder().encode(changed))
        XCTAssertEqual(again, changed)
    }

    func testStretchAndTilt() {
        let base = MeshOps.grounded(SampleModels.coupe())
        let size = base.bounds.size
        var edits = ScanEdits()
        edits.stretch = SIMD3(1, 2, 1)
        var b = CrispyModel(parts: EditPipeline.shaped(base, edits: edits).parts).bounds
        XCTAssertEqual(b.size.y, size.y * 2, accuracy: 1e-3)
        XCTAssertEqual(b.min.y, 0, accuracy: 1e-5)

        edits = ScanEdits()
        edits.tiltRotation = simd_quatf(angle: .pi / 2, axis: SIMD3(1, 0, 0))
        b = CrispyModel(parts: EditPipeline.shaped(base, edits: edits).parts).bounds
        XCTAssertEqual(b.size.y, size.z, accuracy: 0.01, "tipped onto its tail")

        let frame = EditFrame(rotation: edits.rotation, offset: SIMD3(0.1, 0.2, -0.3), scale: 1.5, stretch: SIMD3(0.5, 2, 1.25))
        let p = SIMD3<Float>(0.3, -0.4, 0.8)
        XCTAssertLessThan(simd_distance(frame.invert(frame.apply(p)), p), 1e-5)
        let v = SIMD3<Float>(0.2, 0.1, -0.5)
        XCTAssertLessThan(simd_distance(frame.invertVector(frame.apply(v) - frame.apply(.zero)), v), 1e-5)
    }

    func testTrianglesNearFindsSelection() {
        let model = ball()
        let engine = SculptEngine(model: model)
        let hits = engine.triangles(near: SIMD3(0, 1, 0), radius: 0.2)
        XCTAssertFalse(hits.isEmpty)
        XCTAssertLessThan(hits.count, model.triangleCount / 4)
    }

    func testPrimitivesAreClosedAndFaceOut() {
        for primitive in Primitive.allCases {
            let part = primitive.part()
            XCTAssertGreaterThan(part.triangleCount, 50, primitive.rawValue)
            let model = CrispyModel(parts: [part])
            let b = model.bounds
            XCTAssertEqual(b.min.y, 0, accuracy: 1e-4, primitive.rawValue)
            XCTAssertLessThanOrEqual(simd_reduce_max(b.size), 1.0001, primitive.rawValue)
            if primitive != .plane {
                XCTAssertEqual(WeldedMesh(model).boundaryLoops().count, 0, "\(primitive.rawValue) is closed")
                // Outward faces: the signed volume is positive.
                var volume: Float = 0
                var i = 0
                while i + 2 < part.indices.count {
                    let a = part.positions[Int(part.indices[i])], c1 = part.positions[Int(part.indices[i + 1])]
                    let c2 = part.positions[Int(part.indices[i + 2])]
                    volume += simd_dot(a, simd_cross(c1, c2)) / 6
                    i += 3
                }
                XCTAssertGreaterThan(volume, 0, "\(primitive.rawValue) faces outward")
            }
        }
    }

    func testSliceAndCapCloses() {
        let model = ball()
        let cut = MeshTools.slice(model, point: SIMD3(0, 0.3, 0), normal: SIMD3(0, 1, 0), cap: true)
        XCTAssertEqual(cut.bounds.min.y, 0.3, accuracy: 1e-4, "clean edge right on the plane")
        XCTAssertEqual(WeldedMesh(cut).boundaryLoops().count, 0, "the cut is closed")
        let open = MeshTools.slice(model, point: SIMD3(0, 0.3, 0), normal: SIMD3(0, 1, 0), cap: false)
        XCTAssertEqual(WeldedMesh(open).boundaryLoops().count, 1)
        // A cut through a textured box with seams also closes.
        let box = MeshTools.slice(body(), point: SIMD3(0, 0.5, 0), normal: SIMD3(0, 1, 0), cap: true)
        XCTAssertEqual(box.bounds.min.y, 0.5, accuracy: 1e-4)
        XCTAssertEqual(WeldedMesh(box).boundaryLoops().count, 0)
    }

    func testEarClipConcave() {
        // An L shape: six corners, four triangles.
        let points: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(2, 0), SIMD2(2, 1), SIMD2(1, 1), SIMD2(1, 2), SIMD2(0, 2)]
        let tris = MeshTools.earClip(points)
        XCTAssertEqual(tris.count, 4)
        var area: Float = 0
        for t in tris {
            let a = points[t.0], b = points[t.1], c = points[t.2]
            let signed = ((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) / 2
            XCTAssertGreaterThan(signed, 0)
            area += signed
        }
        XCTAssertEqual(area, 3, accuracy: 1e-5)
    }

    func testDuplicateSelectsTheCopy() {
        let model = SampleModels.coupe()
        let result = MeshTools.duplicate(model, [0, 1]) { $0 + SIMD3(5, 0, 0) }
        XCTAssertEqual(result.model.triangleCount, model.triangleCount + 2)
        XCTAssertEqual(result.copy.count, 2)
        let part = result.model.parts[0]
        for t in result.copy {
            XCTAssertLessThan(t, part.triangleCount)
            XCTAssertGreaterThan(part.positions[Int(part.indices[t * 3])].x, 3)
        }
    }

    func testMoveSelectionVertices() {
        let model = MeshTools.subdivide(body())
        let engine = SculptEngine(model: model)
        let center = engine.beginTransform(triangles: [0, 1, 2, 3])
        engine.applyTransform { $0 + SIMD3(0, 2, 0) }
        engine.endTransform()
        var moved = model
        engine.mesh.write(to: &moved)
        XCTAssertGreaterThan(moved.bounds.max.y, model.bounds.max.y + 0.5)
        XCTAssertNotEqual(center, .zero)
        XCTAssertEqual(WeldedMesh(moved).count, WeldedMesh(model).count, "seam copies moved together")
    }
}
