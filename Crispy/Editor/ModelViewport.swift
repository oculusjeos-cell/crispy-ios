import SceneKit
import simd
import SwiftUI
import UIKit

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
        camera.fieldOfView = 38
        camera.zNear = 0.005
        camera.zFar = 500
        camera.wantsHDR = true
        camera.wantsExposureAdaptation = false
        camera.bloomIntensity = 0.15
        let node = SCNNode()
        node.camera = camera
        let radius = max(simd_length(bounds.size) / 2, 0.02)
        let distance = radius / tan(19 * Float.pi / 180) * 1.12
        let target = bounds.center
        let direction = simd_normalize(SIMD3<Float>(0.75, 0.42, 1))
        let eye = target + direction * distance
        node.simdPosition = eye
        node.simdLook(at: target)
        node.name = "camera"
        return node
    }
}

struct ModelViewport: UIViewRepresentable {
    var model: CrispyModel
    var showNose: Bool
    var onTap: ((SIMD3<Float>, SIMD3<Float>) -> Void)?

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
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        view.addGestureRecognizer(tap)
        context.coordinator.view = view
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onTap = onTap
        guard let scene = view.scene else { return }
        if coordinator.version != context.coordinator.pendingVersion(for: model) {
            scene.rootNode.childNode(withName: "model", recursively: false)?.removeFromParentNode()
            let node = SceneBuilder.node(for: model)
            scene.rootNode.addChildNode(node)
            coordinator.version = coordinator.pendingVersion(for: model)
            let bounds = model.bounds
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
        let nose = scene.rootNode.childNode(withName: "nose", recursively: false)
        if showNose, nose == nil {
            let length = max(model.bounds.size.z, model.bounds.size.x) * 1.25
            scene.rootNode.addChildNode(SceneBuilder.noseArrow(length: max(length, 0.05)))
        } else if !showNose {
            nose?.removeFromParentNode()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject {
        weak var view: SCNView?
        var onTap: ((SIMD3<Float>, SIMD3<Float>) -> Void)?
        var version = -1
        var framedRadius: Float = 0

        /// A cheap fingerprint of the model so geometry is rebuilt only when it changes.
        func pendingVersion(for model: CrispyModel) -> Int {
            var hasher = Hasher()
            hasher.combine(model.parts.count)
            for part in model.parts {
                hasher.combine(part.name)
                hasher.combine(part.positions.count)
                hasher.combine(part.indices.count)
                if let first = part.positions.first { hasher.combine(first.x); hasher.combine(first.y); hasher.combine(first.z) }
                if let last = part.positions.last { hasher.combine(last.x); hasher.combine(last.y); hasher.combine(last.z) }
                hasher.combine(part.material.metallic)
                hasher.combine(part.material.roughness)
                hasher.combine(part.material.baseColor.x)
                hasher.combine(part.material.baseColor.y)
                hasher.combine(part.material.baseColor.z)
                if let texture = part.texture { hasher.combine(ObjectIdentifier(texture)) }
            }
            return hasher.finalize()
        }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view, let onTap else { return }
            let point = gesture.location(in: view)
            let hits = view.hitTest(point, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue,
                                                     .ignoreHiddenNodes: true])
            guard let hit = hits.first(where: { $0.node.parent?.name == "model" }) else { return }
            let p = hit.worldCoordinates, n = hit.worldNormal
            onTap(SIMD3(p.x, p.y, p.z), simd_normalize(SIMD3(n.x, n.y, n.z)))
        }
    }
}
