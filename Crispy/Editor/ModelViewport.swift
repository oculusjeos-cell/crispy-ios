import SceneKit
import simd
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Turns CrispyModel parts into SceneKit nodes and sets up a soft studio stage.
enum SceneBuilder {
    /// SceneKit's texture origin is the top left, so V is flipped from the USD convention.
    static func geometry(for part: MeshPart) -> SCNGeometry {
        var sources = [SCNGeometrySource(vertices: part.positions.map { SCNVector3($0.x, $0.y, $0.z) })]
        if part.hasNormals { sources.append(SCNGeometrySource(normals: part.normals.map { SCNVector3($0.x, $0.y, $0.z) })) }
        if part.hasUVs {
            sources.append(SCNGeometrySource(textureCoordinates: part.uvs.map { CGPoint(x: CGFloat($0.x), y: CGFloat(1 - $0.y)) }))
        }
        if part.hasColors {
            var data = Data(capacity: part.colors.count * 16)
            for c in part.colors { data.appendLE(c.x); data.appendLE(c.y); data.appendLE(c.z); data.appendLE(c.w) }
            sources.append(SCNGeometrySource(data: data, semantic: .color, vectorCount: part.colors.count,
                                             usesFloatComponents: true, componentsPerVector: 4,
                                             bytesPerComponent: 4, dataOffset: 0, dataStride: 16))
        }
        let element = SCNGeometryElement(indices: part.indices, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: sources, elements: [element])
        geometry.materials = [material(for: part)]
        return geometry
    }

    static func material(for part: MeshPart) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        let c = part.material.baseColor
        let tint = UIColor(red: CGFloat(srgb(c.x)), green: CGFloat(srgb(c.y)), blue: CGFloat(srgb(c.z)), alpha: CGFloat(c.w))
        if let texture = part.texture, part.hasUVs {
            m.diffuse.contents = texture
            m.multiply.contents = tint
            m.diffuse.wrapS = .repeat
            m.diffuse.wrapT = .repeat
            if part.material.usesAlpha {
                m.transparent.contents = texture
                m.transparencyMode = .aOne
                m.blendMode = .alpha
                m.writesToDepthBuffer = false
            }
        } else {
            m.diffuse.contents = tint
        }
        m.metalness.contents = NSNumber(value: part.material.metallic)
        m.roughness.contents = NSNumber(value: part.material.roughness)
        m.isDoubleSided = part.material.doubleSided
        return m
    }

    static func srgb(_ linear: Float) -> Float {
        linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055
    }

    static func node(for model: CrispyModel) -> SCNNode {
        let root = SCNNode()
        root.name = "model"
        for part in model.parts where part.triangleCount > 0 {
            let node = SCNNode(geometry: geometry(for: part))
            node.name = part.name
            node.castsShadow = true
            root.addChildNode(node)
        }
        return root
    }

    /// Stage with a studio environment, key light shadow and an invisible shadow catcher floor.
    static func stage() -> SCNScene {
        let scene = SCNScene()
        scene.lightingEnvironment.contents = studioEnvironment()
        scene.lightingEnvironment.intensity = 1.6

        let key = SCNLight()
        key.type = .directional
        key.intensity = 900
        key.castsShadow = true
        key.shadowMode = .deferred
        key.shadowColor = UIColor(white: 0, alpha: 0.45)
        key.shadowRadius = 12
        key.shadowSampleCount = 16
        key.automaticallyAdjustsShadowProjection = true
        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.eulerAngles = SCNVector3(-Float.pi / 2.4, Float.pi / 6, 0)
        keyNode.name = "key"
        scene.rootNode.addChildNode(keyNode)

        let floor = SCNFloor()
        floor.reflectivity = 0
        let floorMaterial = SCNMaterial()
        floorMaterial.lightingModel = .shadowOnly
        floor.materials = [floorMaterial]
        let floorNode = SCNNode(geometry: floor)
        floorNode.name = "floor"
        scene.rootNode.addChildNode(floorNode)
        return scene
    }

    /// Equirectangular studio: dark room, a big soft top box and two side strips.
    static func studioEnvironment(width: Int = 1024, height: Int = 512) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height))
        return renderer.image { ctx in
            let c = ctx.cgContext
            let space = CGColorSpaceCreateDeviceRGB()
            let colors = [UIColor(white: 0.32, alpha: 1).cgColor, UIColor(white: 0.08, alpha: 1).cgColor,
                          UIColor(white: 0.03, alpha: 1).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 0.5, 1]) {
                c.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: height), options: [])
            }
            c.setFillColor(UIColor(white: 1, alpha: 1).cgColor)
            c.fill(CGRect(x: 0, y: 0, width: width, height: height / 9))
            c.setFillColor(UIColor(white: 0.85, alpha: 1).cgColor)
            for x in [0.18, 0.68] {
                c.fill(CGRect(x: CGFloat(x) * CGFloat(width), y: CGFloat(height) * 0.22,
                              width: CGFloat(width) * 0.05, height: CGFloat(height) * 0.26))
            }
        }
    }

    /// Flat arrow on the ground pointing +Z (the nose direction for Redline).
    static func noseArrow(length: Float) -> SCNNode {
        let path = UIBezierPath()
        let l = CGFloat(length), w = l * 0.32
        path.move(to: CGPoint(x: 0, y: l / 2))
        path.addLine(to: CGPoint(x: w / 2, y: l / 2 - w * 0.7))
        path.addLine(to: CGPoint(x: w / 5, y: l / 2 - w * 0.7))
        path.addLine(to: CGPoint(x: w / 5, y: -l / 2))
        path.addLine(to: CGPoint(x: -w / 5, y: -l / 2))
        path.addLine(to: CGPoint(x: -w / 5, y: l / 2 - w * 0.7))
        path.addLine(to: CGPoint(x: -w / 2, y: l / 2 - w * 0.7))
        path.close()
        let shape = SCNShape(path: path, extrusionDepth: 0)
        let m = SCNMaterial()
        m.diffuse.contents = UIColor(Theme.accent).withAlphaComponent(0.85)
        m.lightingModel = .constant
        m.isDoubleSided = true
        shape.materials = [m]
        let node = SCNNode(geometry: shape)
        node.eulerAngles = SCNVector3(Float.pi / 2, 0, 0)
        node.position = SCNVector3(0, 0.002, 0)
        node.name = "nose"
        return node
    }

    /// A camera placed to frame `bounds` from the front three-quarter view.
    static func camera(for bounds: Bounds) -> SCNNode {
        let camera = SCNCamera()
        // Fit by width: phones are tall, so the narrow side decides whether the model fits.
        camera.projectionDirection = .horizontal
        camera.fieldOfView = 50
        camera.zNear = 0.005
        camera.zFar = 500
        camera.wantsHDR = true
        camera.wantsExposureAdaptation = false
        camera.bloomIntensity = 0.15
        let node = SCNNode()
        node.camera = camera
        let radius = max(simd_length(bounds.size) / 2, 0.02)
        // Far enough that the whole model fits with room to spare, aimed low so it sits above the tool panel.
        let distance = radius / tan(25 * Float.pi / 180) * 1.2
        let target = bounds.center - SIMD3<Float>(0, radius * 0.45, 0)
        let direction = simd_normalize(SIMD3<Float>(0.75, 0.42, 1))
        let eye = target + direction * distance
        node.simdPosition = eye
        node.simdLook(at: target)
        node.name = "camera"
        return node
    }
}

/// What a one finger drag on the model does.
enum ViewportMode: Equatable {
    /// Drags orbit the camera.
    case orbit
    /// Drags on the model paint a brush; drags on the background still orbit. `radius` is in screen points.
    case brush(radius: CGFloat)
    /// Drags on the move handles turn or stretch the model.
    case gizmo
}

/// Callbacks from the viewport, all in the shown model's frame.
struct ViewportActions {
    var onTap: ((SIMD3<Float>, SIMD3<Float>) -> Void)?
    /// Brush began (true) or moved (false) at a point, with its radius in model units.
    var onBrush: ((SIMD3<Float>, Float, Bool) -> Void)?
    /// Total movement of the finger since the brush began, in model units at the touched depth.
    var onBrushDrag: ((SIMD3<Float>) -> Void)?
    var onBrushEnd: (() -> Void)?
    var onGizmoBegin: (() -> Void)?
    var onTranslate: ((Int, Float) -> Void)?
    var onRotate: ((Int, Float) -> Void)?
    var onStretch: ((Int, Float) -> Void)?
    var onGizmoEnd: (() -> Void)?
}

struct ModelViewport: UIViewRepresentable {
    var model: CrispyModel
    var revision: Int
    var showNose: Bool
    var mode: ViewportMode = .orbit
    var overlay: MeshPart?
    var overlayRevision = 0
    /// Where the move handles sit (the model's center when nil) and whether they have move arrows.
    var gizmoCenter: SIMD3<Float>?
    var gizmoMoves = false
    /// Size of the move handles in model units; picked from the model when nil.
    var gizmoSize: Float?
    var actions = ViewportActions()

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .clear
        view.scene = SceneBuilder.stage()
        view.allowsCameraControl = true
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.inertiaEnabled = true
        view.antialiasingMode = .multisampling4X
        view.rendersContinuously = false
        view.isJitteringEnabled = false
        view.accessibilityIdentifier = "modelViewport"
        let coordinator = context.coordinator
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tapped(_:)))
        view.addGestureRecognizer(tap)
        let stroke = StrokeGestureRecognizer(target: coordinator, action: #selector(Coordinator.stroked(_:)))
        stroke.maximumNumberOfTouches = 1
        stroke.delegate = coordinator
        view.addGestureRecognizer(stroke)
        coordinator.stroke = stroke
        coordinator.view = view
        coordinator.wireCameraGestures()
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        let coordinator = context.coordinator
        coordinator.actions = actions
        coordinator.mode = mode
        coordinator.wireCameraGestures()
        guard let scene = view.scene else { return }
        if coordinator.version != revision {
            scene.rootNode.childNode(withName: "model", recursively: false)?.removeFromParentNode()
            let node = SceneBuilder.node(for: model)
            scene.rootNode.addChildNode(node)
            coordinator.version = revision
            let bounds = model.bounds
            coordinator.bounds = bounds
            let radius = simd_length(bounds.size)
            if view.pointOfView?.name != "camera" || abs(radius - coordinator.framedRadius) > coordinator.framedRadius * 0.3 {
                view.pointOfView?.removeFromParentNode()
                let camera = SceneBuilder.camera(for: bounds)
                scene.rootNode.addChildNode(camera)
                view.pointOfView = camera
                view.defaultCameraController.target = SCNVector3(bounds.center.x, bounds.center.y, bounds.center.z)
                coordinator.framedRadius = radius
            }
        }
        if coordinator.overlayVersion != overlayRevision || (overlay == nil) != (coordinator.overlayNode == nil) {
            coordinator.overlayNode?.removeFromParentNode()
            coordinator.overlayNode = nil
            if let overlay, overlay.triangleCount > 0 {
                let node = SceneBuilder.overlayNode(for: overlay)
                scene.rootNode.addChildNode(node)
                coordinator.overlayNode = node
            }
            coordinator.overlayVersion = overlayRevision
        }
        let nose = scene.rootNode.childNode(withName: "nose", recursively: false)
        if showNose, nose == nil {
            let length = max(model.bounds.size.z, model.bounds.size.x) * 1.25
            scene.rootNode.addChildNode(SceneBuilder.noseArrow(length: max(length, 0.05)))
        } else if !showNose {
            nose?.removeFromParentNode()
        }
        coordinator.updateGizmo(show: mode == .gizmo, center: gizmoCenter, moves: gizmoMoves, size: gizmoSize)
        if case .brush = mode {} else { coordinator.hideCursor() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var view: SCNView?
        weak var stroke: StrokeGestureRecognizer?
        var actions = ViewportActions()
        var mode: ViewportMode = .orbit
        var version = -1
        var overlayVersion = -1
        var overlayNode: SCNNode?
        var framedRadius: Float = 0
        var bounds = Bounds(min: .zero, max: .zero)
        private var wired = Set<ObjectIdentifier>()
        private var cursor: SCNNode?
        private var gizmo: SCNNode?
        private var gizmoSize: Float = 0
        private var gizmoHasArrows = false

        // Drag state.
        private enum Drag {
            case brush(startDepth: Float, startPoint: SIMD3<Float>, startScreen: CGPoint)
            case rotate(axis: Int, lastAngle: Float)
            case stretch(axis: Int, last: CGPoint)
            case move(axis: Int, last: CGPoint)
        }
        private var drag: Drag?

        /// SceneKit's own camera drags wait until a brush drag is ruled out.
        func wireCameraGestures() {
            guard let view, let stroke else { return }
            for g in view.gestureRecognizers ?? [] where g !== stroke && g is UIPanGestureRecognizer {
                let id = ObjectIdentifier(g)
                if wired.contains(id) { continue }
                g.require(toFail: stroke)
                wired.insert(id)
            }
        }

        // MARK: Hit testing

        private func modelHit(at point: CGPoint) -> SCNHitTestResult? {
            guard let view else { return nil }
            let hits = view.hitTest(point, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue, .ignoreHiddenNodes: true])
            return hits.first(where: { $0.node.parent?.name == "model" })
        }

        private func gizmoHit(at point: CGPoint) -> String? {
            guard let view, let gizmo else { return nil }
            let hits = view.hitTest(point, options: [.searchMode: SCNHitTestSearchMode.all.rawValue, .ignoreHiddenNodes: true,
                                                     .rootNode: gizmo])
            return hits.compactMap { $0.node.name }.first { $0.hasPrefix("gizmo.") }
        }

        /// Size of one screen point at a depth, in model units.
        private func worldPerPoint(at screen: CGPoint, depth: Float) -> Float {
            guard let view else { return 0.001 }
            let a = view.unprojectPoint(SCNVector3(Float(screen.x), Float(screen.y), depth))
            let b = view.unprojectPoint(SCNVector3(Float(screen.x) + 10, Float(screen.y), depth))
            return simd_distance(SIMD3(a.x, a.y, a.z), SIMD3(b.x, b.y, b.z)) / 10
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard gesture === stroke, let stroke else { return true }
            let start = stroke.startLocation
            switch mode {
            case .orbit:
                return false
            case .brush:
                return actions.onBrush != nil && modelHit(at: start) != nil
            case .gizmo:
                return gizmoHit(at: start) != nil
            }
        }

        // MARK: Gestures

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let onTap = actions.onTap else { return }
            let point = gesture.location(in: view)
            guard let hit = modelHit(at: point) else { return }
            let p = hit.worldCoordinates, n = hit.worldNormal
            onTap(SIMD3(p.x, p.y, p.z), simd_normalize(SIMD3(n.x, n.y, n.z)))
        }

        @objc func stroked(_ gesture: StrokeGestureRecognizer) {
            guard let view else { return }
            let point = gesture.location(in: view)
            switch gesture.state {
            case .began:
                beginDrag(at: gesture.startLocation, current: point)
            case .changed:
                moveDrag(to: point)
            case .ended, .cancelled, .failed:
                endDrag()
            default:
                break
            }
        }

        private func beginDrag(at start: CGPoint, current: CGPoint) {
            guard let view else { return }
            switch mode {
            case .orbit:
                drag = nil
            case let .brush(radius):
                guard let hit = modelHit(at: start) else { drag = nil; return }
                let p = SIMD3<Float>(hit.worldCoordinates.x, hit.worldCoordinates.y, hit.worldCoordinates.z)
                let depth = view.projectPoint(hit.worldCoordinates).z
                let worldRadius = Float(radius) * worldPerPoint(at: start, depth: depth)
                drag = .brush(startDepth: depth, startPoint: p, startScreen: start)
                showCursor(at: p, normal: SIMD3(hit.worldNormal.x, hit.worldNormal.y, hit.worldNormal.z), radius: worldRadius)
                actions.onBrush?(p, worldRadius, true)
                moveDrag(to: current)
            case .gizmo:
                guard let name = gizmoHit(at: start), let axis = Int(String(name.last ?? "x")) else { drag = nil; return }
                if name.hasPrefix("gizmo.rot") {
                    drag = .rotate(axis: axis, lastAngle: screenAngle(of: start))
                } else if name.hasPrefix("gizmo.mov") {
                    drag = .move(axis: axis, last: start)
                } else {
                    drag = .stretch(axis: axis, last: start)
                }
                actions.onGizmoBegin?()
                UISelectionFeedbackGenerator().selectionChanged()
                moveDrag(to: current)
            }
        }

        private func moveDrag(to point: CGPoint) {
            guard let view, let drag else { return }
            switch drag {
            case let .brush(depth, startPoint, startScreen):
                if case let .brush(radius) = mode {
                    if let hit = modelHit(at: point) {
                        let p = SIMD3<Float>(hit.worldCoordinates.x, hit.worldCoordinates.y, hit.worldCoordinates.z)
                        let hitDepth = view.projectPoint(hit.worldCoordinates).z
                        let worldRadius = Float(radius) * worldPerPoint(at: point, depth: hitDepth)
                        showCursor(at: p, normal: SIMD3(hit.worldNormal.x, hit.worldNormal.y, hit.worldNormal.z), radius: worldRadius)
                        if point != startScreen { actions.onBrush?(p, worldRadius, false) }
                    }
                }
                // Grab follows the finger on the plane facing the camera at the touched depth.
                let now = view.unprojectPoint(SCNVector3(Float(point.x), Float(point.y), depth))
                actions.onBrushDrag?(SIMD3(now.x, now.y, now.z) - startPoint)
            case let .rotate(axis, lastAngle):
                let angle = screenAngle(of: point)
                var delta = angle - lastAngle
                if delta > .pi { delta -= 2 * .pi }
                if delta < -.pi { delta += 2 * .pi }
                self.drag = .rotate(axis: axis, lastAngle: angle)
                actions.onRotate?(axis, delta * axisFacing(axis))
            case let .stretch(axis, last):
                guard let ends = projectedAxis(axis) else { return }
                let dir = CGPoint(x: ends.1.x - ends.0.x, y: ends.1.y - ends.0.y)
                let length = max(hypot(dir.x, dir.y), 1)
                let moved = ((point.x - last.x) * dir.x + (point.y - last.y) * dir.y) / length
                self.drag = .stretch(axis: axis, last: point)
                actions.onStretch?(axis, Float(max(0.5, 1 + moved / length)))
            case let .move(axis, last):
                guard let ends = projectedAxis(axis) else { return }
                let dir = CGPoint(x: ends.1.x - ends.0.x, y: ends.1.y - ends.0.y)
                let length = max(hypot(dir.x, dir.y), 1)
                let moved = ((point.x - last.x) * dir.x + (point.y - last.y) * dir.y) / length
                self.drag = .move(axis: axis, last: point)
                actions.onTranslate?(axis, Float(moved / length) * gizmoSize)
                if var position = gizmo?.simdPosition {
                    position[axis] += Float(moved / length) * gizmoSize
                    gizmo?.simdPosition = position
                }
            }
        }

        private func endDrag() {
            guard let drag else { return }
            switch drag {
            case .brush: actions.onBrushEnd?()
            case .rotate, .stretch, .move: actions.onGizmoEnd?()
            }
            self.drag = nil
            hideCursor()
        }

        // MARK: Brush cursor

        private func showCursor(at p: SIMD3<Float>, normal: SIMD3<Float>, radius: Float) {
            guard let scene = view?.scene else { return }
            if cursor == nil {
                let ring = SCNTorus(ringRadius: 1, pipeRadius: 0.025)
                let m = SCNMaterial()
                m.lightingModel = .constant
                m.diffuse.contents = UIColor(Theme.accent)
                m.readsFromDepthBuffer = false
                ring.materials = [m]
                let node = SCNNode(geometry: ring)
                node.renderingOrder = 90
                node.name = "cursor"
                scene.rootNode.addChildNode(node)
                cursor = node
            }
            guard let cursor else { return }
            cursor.isHidden = false
            cursor.simdPosition = p
            cursor.simdScale = SIMD3(repeating: max(radius, 1e-5))
            let n = simd_length(normal) > 1e-6 ? simd_normalize(normal) : SIMD3<Float>(0, 1, 0)
            cursor.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: n)
        }

        func hideCursor() { cursor?.isHidden = true }

        // MARK: Gizmo

        func updateGizmo(show: Bool, center: SIMD3<Float>?, moves: Bool, size wanted: Float?) {
            guard let scene = view?.scene else { return }
            if !show {
                gizmo?.removeFromParentNode()
                gizmo = nil
                return
            }
            let size = max(wanted ?? simd_reduce_max(bounds.size) * 0.38, 0.01)
            if gizmo == nil || moves != gizmoHasArrows || (drag == nil && abs(size - gizmoSize) > gizmoSize * 0.25) {
                gizmo?.removeFromParentNode()
                let node = SceneBuilder.gizmo(size: size, arrows: moves)
                scene.rootNode.addChildNode(node)
                gizmo = node
                gizmoSize = size
                gizmoHasArrows = moves
            }
            if drag == nil { gizmo?.simdPosition = center ?? bounds.center }
        }

        private func screenAngle(of point: CGPoint) -> Float {
            guard let view, let gizmo else { return 0 }
            let c = view.projectPoint(gizmo.position)
            return Float(atan2(-(point.y - CGFloat(c.y)), point.x - CGFloat(c.x)))
        }

        /// +1 when the axis points at the camera, so a turn on screen matches the turn of the model.
        private func axisFacing(_ axis: Int) -> Float {
            guard let camera = view?.pointOfView, let gizmo else { return 1 }
            var unit = SIMD3<Float>(0, 0, 0)
            unit[axis] = 1
            return simd_dot(unit, camera.simdWorldPosition - gizmo.simdWorldPosition) >= 0 ? 1 : -1
        }

        private func projectedAxis(_ axis: Int) -> (CGPoint, CGPoint)? {
            guard let view, let gizmo else { return nil }
            var unit = SIMD3<Float>(0, 0, 0)
            unit[axis] = gizmoSize
            let a = view.projectPoint(gizmo.position)
            let tip = gizmo.simdPosition + unit
            let b = view.projectPoint(SCNVector3(tip.x, tip.y, tip.z))
            return (CGPoint(x: CGFloat(a.x), y: CGFloat(a.y)), CGPoint(x: CGFloat(b.x), y: CGFloat(b.y)))
        }
    }
}

/// A one finger pan that gives up as soon as a second finger lands, so pinch and two finger pan still move
/// the camera. Remembers where the finger first touched.
final class StrokeGestureRecognizer: UIPanGestureRecognizer {
    private(set) var startLocation: CGPoint = .zero
    private var hasStart = false

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if !hasStart, let touch = touches.first, let view {
            startLocation = touch.location(in: view)
            hasStart = true
        }
        super.touchesBegan(touches, with: event)
        if (event.allTouches?.count ?? touches.count) > 1, state == .possible { state = .failed }
    }

    override func reset() {
        super.reset()
        hasStart = false
    }
}

extension SceneBuilder {
    /// See through orange highlight for selected triangles.
    static func overlayNode(for part: MeshPart) -> SCNNode {
        let source = SCNGeometrySource(vertices: part.positions.map { SCNVector3($0.x, $0.y, $0.z) })
        let element = SCNGeometryElement(indices: part.indices, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: [source], elements: [element])
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = UIColor(red: 1, green: 0.42, blue: 0.08, alpha: 1)
        m.transparency = 0.55
        m.blendMode = .alpha
        m.isDoubleSided = true
        m.writesToDepthBuffer = false
        geometry.materials = [m]
        let node = SCNNode(geometry: geometry)
        node.name = "overlay"
        node.renderingOrder = 50
        return node
    }

    /// Move handles: a ring per axis to turn and a stick with a cube per axis to stretch. Drawn on top of the model.
    static func gizmo(size: Float, arrows: Bool = false) -> SCNNode {
        let root = SCNNode()
        root.name = "gizmoRoot"
        let colors = [UIColor(red: 1, green: 0.27, blue: 0.3, alpha: 1), UIColor(red: 0.45, green: 0.9, blue: 0.3, alpha: 1),
                      UIColor(red: 0.25, green: 0.55, blue: 1, alpha: 1)]
        func material(_ color: UIColor, hidden: Bool = false) -> SCNMaterial {
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.diffuse.contents = color
            m.readsFromDepthBuffer = false
            if hidden {
                m.colorBufferWriteMask = []
                m.writesToDepthBuffer = false
            }
            return m
        }
        let s = CGFloat(size)
        for axis in 0..<3 {
            // Rings lie in the plane at right angles to their axis. SCNTorus wraps around y.
            let orientation: SCNVector3 = axis == 0 ? SCNVector3(0, 0, Float.pi / 2) : (axis == 2 ? SCNVector3(Float.pi / 2, 0, 0) : SCNVector3(0, 0, 0))
            let ring = SCNTorus(ringRadius: s * 0.85, pipeRadius: s * 0.014)
            ring.materials = [material(colors[axis])]
            let ringNode = SCNNode(geometry: ring)
            ringNode.eulerAngles = orientation
            ringNode.renderingOrder = 100
            root.addChildNode(ringNode)
            let ringHit = SCNTorus(ringRadius: s * 0.85, pipeRadius: s * 0.09)
            ringHit.materials = [material(.clear, hidden: true)]
            let ringHitNode = SCNNode(geometry: ringHit)
            ringHitNode.eulerAngles = orientation
            ringHitNode.name = "gizmo.rot.\(axis)"
            root.addChildNode(ringHitNode)

            var dir = SIMD3<Float>(0, 0, 0)
            dir[axis] = 1
            let reach: Float = arrows ? 1.45 : 1.15
            let stick = SCNCylinder(radius: s * 0.012, height: CGFloat(reach) * s)
            stick.materials = [material(colors[axis])]
            let stickNode = SCNNode(geometry: stick)
            stickNode.simdPosition = dir * (size * reach / 2)
            stickNode.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: dir)
            stickNode.renderingOrder = 101
            root.addChildNode(stickNode)
            let cube = SCNBox(width: s * 0.11, height: s * 0.11, length: s * 0.11, chamferRadius: s * 0.015)
            cube.materials = [material(colors[axis])]
            let cubeNode = SCNNode(geometry: cube)
            cubeNode.simdPosition = dir * (size * 1.18)
            cubeNode.renderingOrder = 102
            root.addChildNode(cubeNode)
            let cubeHit = SCNBox(width: s * 0.32, height: s * 0.32, length: s * 0.32, chamferRadius: 0)
            cubeHit.materials = [material(.clear, hidden: true)]
            let cubeHitNode = SCNNode(geometry: cubeHit)
            cubeHitNode.simdPosition = dir * (size * 1.18)
            cubeHitNode.name = "gizmo.str.\(axis)"
            root.addChildNode(cubeHitNode)
            if arrows {
                let cone = SCNCone(topRadius: 0, bottomRadius: s * 0.08, height: s * 0.24)
                cone.materials = [material(colors[axis])]
                let coneNode = SCNNode(geometry: cone)
                coneNode.simdPosition = dir * (size * 1.55)
                coneNode.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: dir)
                coneNode.renderingOrder = 103
                root.addChildNode(coneNode)
                let coneHit = SCNBox(width: s * 0.36, height: s * 0.36, length: s * 0.36, chamferRadius: 0)
                coneHit.materials = [material(.clear, hidden: true)]
                let coneHitNode = SCNNode(geometry: coneHit)
                coneHitNode.simdPosition = dir * (size * 1.55)
                coneHitNode.name = "gizmo.mov.\(axis)"
                root.addChildNode(coneHitNode)
            }
        }
        return root
    }
}
