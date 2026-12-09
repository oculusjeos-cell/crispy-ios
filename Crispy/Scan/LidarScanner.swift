import SwiftUI

#if !targetEnvironment(simulator)
import ARKit
import AVFoundation
import CoreImage
import RealityKit

/// Crispy's own scanner: ARKit LiDAR mesh plus photos. Works where Apple's Object Capture won't start.
@MainActor
final class LidarScanModel: NSObject, ObservableObject, ARSessionDelegate {
    enum Phase: Equatable { case starting, aim, boxed, capturing, building(String), failed(String) }

    let scan: Scan
    let store: ScanStore
    let arView: ARView

    @Published private(set) var phase: Phase = .starting
    @Published private(set) var advice = ScanAdvice(level: .warn, text: "Starting the camera", symbol: "camera.fill")
    @Published private(set) var cameraDenied = false
    @Published var box: ScanBox? { didSet { boxEntity.update(box) } }
    @Published private(set) var ring = CoverageRing()
    @Published private(set) var lapIndex = 0
    @Published private(set) var photos = 0
    @Published private(set) var azimuth: Double = 0
    @Published private(set) var startedSlowly = false

    let laps: [ScanLap]
    private let boxEntity: BoxEntity
    private var keyframes: [ScanKeyframe] = []
    private var groundY: Float = 0
    private var lastProcessed: TimeInterval = 0
    private var lastPose: (time: TimeInterval, position: SIMD3<Float>, forward: SIMD3<Float>)?
    private var lastKeyframe: (position: SIMD3<Float>, forward: SIMD3<Float>)?
    private var writing = 0
    private var startTime = Date()
    private let writer = DispatchQueue(label: "crispy.scan.photos", qos: .userInitiated)
    private let context = CIContext()

    init(scan: Scan, store: ScanStore) {
        self.scan = scan
        self.store = store
        laps = ScanLap.laps(for: scan.mode)
        arView = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        boxEntity = BoxEntity()
        super.init()
        arView.session.delegate = self
        arView.renderOptions.insert(.disableMotionBlur)
        arView.scene.addAnchor(boxEntity.anchor)
    }

    var lap: ScanLap { laps[min(lapIndex, laps.count - 1)] }
    var canFinish: Bool {
        photos >= (scan.mode == .car ? 40 : 24) && (lapIndex > 0 || ring.fraction >= 0.7)
    }
    var allLapsDone: Bool { lapIndex >= laps.count }

    // MARK: Session

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            run()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor [weak self] in
                    if granted { self?.run() } else { self?.cameraDenied = true }
                }
            }
        default:
            cameraDenied = true
        }
    }

    private func run() {
        cameraDenied = false
        guard ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) else {
            phase = .failed("This iPhone has no LiDAR scanner, so it can't build 3D models.")
            return
        }
        let config = ARWorldTrackingConfiguration()
        config.sceneReconstruction = .mesh
        config.planeDetection = [.horizontal]
        config.isLightEstimationEnabled = true
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { config.frameSemantics.insert(.sceneDepth) }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        }
        // Lets each photo be taken at the camera's full resolution.
        if let format = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing {
            config.videoFormat = format
        }
        arView.debugOptions.insert(.showSceneUnderstanding)
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        startTime = Date()
        phase = .starting
        startedSlowly = false
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, self.phase == .starting else { return }
            self.startedSlowly = true
        }
    }

    func pause() {
        arView.session.pause()
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        MainActor.assumeIsolated { self.process(frame) }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        MainActor.assumeIsolated {
            self.phase = .failed("The camera stopped: \(message)")
        }
    }

    nonisolated func sessionWasInterrupted(_ session: ARSession) {}

    private func process(_ frame: ARFrame) {
        let now = frame.timestamp
        guard now - lastProcessed > 0.1 else { return }
        lastProcessed = now
        let camera = frame.camera
        let position = SIMD3(camera.transform.columns.3.x, camera.transform.columns.3.y, camera.transform.columns.3.z)
        let forward = -SIMD3(camera.transform.columns.2.x, camera.transform.columns.2.y, camera.transform.columns.2.z)

        var c = ScanConditions(mode: scan.mode)
        switch camera.trackingState {
        case .normal: c.tracking = .normal
        case .notAvailable: c.tracking = .unavailable
        case .limited(let reason):
            switch reason {
            case .initializing: c.tracking = .starting
            case .excessiveMotion: c.tracking = .tooFast
            case .insufficientFeatures: c.tracking = .featureless
            case .relocalizing: c.tracking = .relocalizing
            @unknown default: c.tracking = .starting
            }
        }
        c.lux = frame.lightEstimate.map { Float($0.ambientIntensity) }
        if let last = lastPose, now > last.time {
            let dt = Float(now - last.time)
            c.speed = simd_length(position - last.position) / dt
            c.turnRate = acos(min(1, max(-1, simd_dot(forward, last.forward)))) / dt
        }
        lastPose = (now, position, forward)

        if phase == .starting, c.tracking == .normal { phase = .aim }

        if let box, phase == .capturing || phase == .boxed {
            c.gap = box.distance(to: position)
            if let p = arView.project(box.middle) {
                let inset = arView.bounds.insetBy(dx: -40, dy: -40)
                c.boxOnScreen = inset.contains(p) && simd_dot(box.middle - position, forward) > 0
            } else {
                c.boxOnScreen = false
            }
            azimuth = box.bearing(of: position).azimuth
        }
        let next = ScanGuide.advise(c)
        if next != advice { advice = next }

        if phase == .capturing, advice.level == .good { capture(frame, position: position, forward: forward) }
    }

    // MARK: Picking the object

    private func meshPoints() -> [SIMD3<Float>] {
        let anchors = arView.session.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? []
        var points: [SIMD3<Float>] = []
        for anchor in anchors { MeshReader.appendVertices(of: anchor, to: &points) }
        return points
    }

    /// Tap on the object: find it in the LiDAR mesh and box it.
    func select(at location: CGPoint) {
        // Only while aiming: a stray tap later must never move the box.
        guard phase == .aim else { return }
        let points = meshPoints()
        var hit: SIMD3<Float>?
        if let ray = arView.ray(through: location) {
            hit = BoxFitter.pick(points: points, origin: ray.origin, direction: ray.direction)
        }
        if hit == nil, let result = arView.raycast(from: location, allowing: .estimatedPlane, alignment: .any).first {
            let t = result.worldTransform.columns.3
            hit = SIMD3(t.x, t.y, t.z)
        }
        guard let hit else {
            advice = ScanAdvice(level: .warn, text: "Couldn't see that yet. Move around it a bit, then tap again",
                                symbol: "hand.tap.fill")
            return
        }
        let reach: Float = scan.mode == .car ? 3 : 0.8
        groundY = planeHeight(below: hit) ?? BoxFitter.groundHeight(points: points, near: hit, radius: reach)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            box = BoxFitter.fit(points: points, hit: hit, groundY: groundY, mode: scan.mode,
                                viewer: arView.cameraTransform.translation)
            phase = .boxed
        }
    }

    private func planeHeight(below hit: SIMD3<Float>) -> Float? {
        let planes = arView.session.currentFrame?.anchors.compactMap { $0 as? ARPlaneAnchor } ?? []
        let heights = planes.filter { $0.alignment == .horizontal }.map { $0.transform.columns.3.y }
            .filter { $0 <= hit.y + 0.02 && $0 > hit.y - (scan.mode == .car ? 2.5 : 1.2) }
        return heights.max()
    }

    func repick() {
        withAnimation { box = nil; phase = .aim }
    }

    /// Where a screen point lands on the ground the box stands on.
    func groundPoint(at location: CGPoint) -> SIMD3<Float>? {
        guard let ray = arView.ray(through: location), abs(ray.direction.y) > 1e-4 else { return nil }
        let t = (groundY - ray.origin.y) / ray.direction.y
        guard t > 0, t < 30 else { return nil }
        return ray.origin + ray.direction * t
    }

    // MARK: Capturing

    func startCapture() {
        guard box != nil else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        if photos == 0 {
            ring.reset()
            lapIndex = 0
        }
        withAnimation { phase = .capturing }
    }

    /// Back to the box mid-scan; photos taken so far are kept.
    func adjustBox() {
        guard phase == .capturing else { return }
        withAnimation { phase = .boxed }
    }

    /// Whether a screen point is on the box (with some slack), so drags only start on it.
    func boxContains(screen point: CGPoint, slack: CGFloat = 50) -> Bool {
        guard let box else { return false }
        let projected = box.corners.compactMap { arView.project($0) }.map { SIMD2(Float($0.x), Float($0.y)) }
        guard projected.count == 8 else { return false }
        let hull = ConvexHull.of(projected)
        guard hull.count >= 3 else { return false }
        var center = SIMD2<Float>(0, 0)
        for p in hull { center += p }
        center /= Float(hull.count)
        let q = SIMD2(Float(point.x), Float(point.y))
        // Grow the outline by the slack, then test the point.
        let grown = hull.map { p -> SIMD2<Float> in
            let d = p - center
            let length = simd_length(d)
            return length > 0 ? p + d / length * Float(slack) : p
        }
        var inside = false
        var j = grown.count - 1
        for i in grown.indices {
            let a = grown[i], b = grown[j]
            if (a.y > q.y) != (b.y > q.y), q.x < (b.x - a.x) * (q.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            j = i
        }
        return inside
    }

    private func capture(_ frame: ARFrame, position: SIMD3<Float>, forward: SIMD3<Float>) {
        guard let box, keyframes.count < maxPhotos, writing == 0 else { return }
        if let last = lastKeyframe {
            let moved = simd_length(position - last.position)
            let turned = acos(min(1, max(-1, simd_dot(forward, last.forward))))
            guard moved > (scan.mode == .car ? 0.3 : 0.07) || turned > 0.13 else { return }
        }
        lastKeyframe = (position, forward)
        writing += 1

        // LiDAR depth from the live frame, for scale and to help the photo reconstruction.
        var depth: (data: Data, width: Int, height: Int)?
        if let map = (frame.smoothedSceneDepth ?? frame.sceneDepth)?.depthMap { depth = DepthIO.copy(map) }

        // A full resolution photo instead of the video frame: much sharper models.
        arView.session.captureHighResolutionFrame { [weak self] hiRes, _ in
            Task { @MainActor in
                guard let self else { return }
                self.save(hiRes ?? frame, depth: depth)
            }
        }

        guard !allLapsDone else { return }
        ring.mark(azimuth: box.bearing(of: position).azimuth)
        if ring.isComplete {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            withAnimation(.spring) {
                lapIndex += 1
                if !allLapsDone { ring.reset() }
            }
        }
    }

    private var maxPhotos: Int { scan.mode == .car ? 200 : 150 }

    private func save(_ frame: ARFrame, depth: (data: Data, width: Int, height: Int)?) {
        let index = keyframes.count
        let name = String(format: "IMG_%04d.heic", index)
        let resolution = frame.camera.imageResolution
        var keyframe = ScanKeyframe(file: name, transform: frame.camera.transform, intrinsics: frame.camera.intrinsics,
                                    width: Float(resolution.width), height: Float(resolution.height))
        let folder = store.imagesFolder(for: scan)
        if let depth {
            keyframe.depthFile = String(format: "DEPTH_%04d.bin", index)
            keyframe.depthWidth = depth.width
            keyframe.depthHeight = depth.height
        }
        keyframes.append(keyframe)
        photos = keyframes.count

        let image = CIImage(cvPixelBuffer: frame.capturedImage)
        let depthURL = keyframe.depthFile.map { folder.appendingPathComponent($0) }
        let url = folder.appendingPathComponent(name)
        writer.async { [context] in
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let data = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: space,
                                                  options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.9])
                ?? context.jpegRepresentation(of: image, colorSpace: space, options: [:])
            try? data?.write(to: url, options: .atomic)
            if let depthURL, let depth { try? depth.data.write(to: depthURL, options: .atomic) }
            Task { @MainActor [weak self] in self?.writing -= 1 }
        }
    }

    // MARK: Building

    /// Saves the capture and a quick LiDAR model, then hands over to the photo reconstruction.
    func finish(onCaptured: @escaping (Int) -> Void) {
        guard let box else { return }
        let anchors = arView.session.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? []
        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        for anchor in anchors { MeshReader.appendTriangles(of: anchor, positions: &positions, indices: &indices) }
        arView.session.pause()
        phase = .building("Saving your photos")
        let meshPositions = positions, meshIndices = indices

        let folder = store.imagesFolder(for: scan)
        let quickModel = store.lidarModelURL(for: scan)
        Task { [weak self] in
            // Let the last photos finish writing.
            for _ in 0..<40 where (self?.writing ?? 0) > 0 { try? await Task.sleep(for: .milliseconds(100)) }
            guard let self else { return }
            let frames = self.keyframes
            let count = frames.count
            await Task.detached(priority: .userInitiated) {
                try? JSONEncoder().encode(frames).write(to: folder.appendingPathComponent(LidarCapture.keyframesFile))
                try? JSONEncoder().encode(box).write(to: folder.appendingPathComponent(LidarCapture.boxFile))
                if let model = LidarCapture.quickModel(positions: meshPositions, indices: meshIndices, box: box,
                                                       frames: frames, folder: folder) {
                    try? USDZWriter.data(for: model).write(to: quickModel, options: .atomic)
                }
            }.value
            onCaptured(count)
        }
    }

    func retryAfterFailure() {
        keyframes.removeAll()
        photos = 0
        lastKeyframe = nil
        box = nil
        run()
    }

}

/// Files a LiDAR capture leaves in the scan's Images folder, and the quick LiDAR model.
enum LidarCapture {
    static let keyframesFile = "keyframes.json"
    static let boxFile = "box.json"

    static func quickModel(positions: [SIMD3<Float>], indices: [UInt32], box: ScanBox, frames: [ScanKeyframe],
                           folder: URL) -> CrispyModel? {
        let part = MeshCutter.cut(positions: positions, indices: indices, box: box)
        guard part.triangleCount >= 20 else { return nil }
        let layout = AtlasBaker.layout(triangles: part.triangleCount)
        var painted = AtlasBaker.unwrap(part, layout: layout)
        let views = frames.map { $0.projector() }
        painted.texture = AtlasBaker.bake(painted, layout: layout, toWorld: box.world, views: views) { index in
            loadPhoto(folder.appendingPathComponent(frames[index].file))
        }
        if painted.texture == nil { painted.uvs = [] }
        return CrispyModel(parts: [painted])
    }

    static func loadPhoto(_ url: URL) -> TextureSampler? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 1280,
                                        kCGImageSourceCreateThumbnailWithTransform: false]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return TextureSampler(image)
    }
}

/// Copies LiDAR depth maps in and out of plain bytes.
enum DepthIO {
    static func copy(_ buffer: CVPixelBuffer) -> (data: Data, width: Int, height: Int)? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_DepthFloat32 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        var data = Data(capacity: width * height * 4)
        for y in 0..<height { data.append(base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self), count: width * 4) }
        return (data, width, height)
    }

    static func buffer(_ data: Data, width: Int, height: Int) -> CVPixelBuffer? {
        guard data.count == width * height * 4 else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_DepthFloat32,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &out)
        guard let out else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        guard let base = CVPixelBufferGetBaseAddress(out) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(out)
        data.withUnsafeBytes { raw in
            for y in 0..<height {
                memcpy(base.advanced(by: y * rowBytes), raw.baseAddress!.advanced(by: y * width * 4), width * 4)
            }
        }
        return out
    }
}

/// Reads ARKit mesh anchors into world-space arrays.
enum MeshReader {
    static func appendVertices(of anchor: ARMeshAnchor, to points: inout [SIMD3<Float>]) {
        let source = anchor.geometry.vertices
        let base = source.buffer.contents().advanced(by: source.offset)
        let transform = anchor.transform
        points.reserveCapacity(points.count + source.count)
        for i in 0..<source.count {
            let v = base.advanced(by: i * source.stride).assumingMemoryBound(to: Float.self)
            let w = transform * SIMD4(v[0], v[1], v[2], 1)
            points.append(SIMD3(w.x, w.y, w.z))
        }
    }

    static func appendTriangles(of anchor: ARMeshAnchor, positions: inout [SIMD3<Float>], indices: inout [UInt32]) {
        let first = UInt32(positions.count)
        appendVertices(of: anchor, to: &positions)
        let faces = anchor.geometry.faces
        guard faces.indexCountPerPrimitive == 3 else { return }
        let base = faces.buffer.contents()
        let total = faces.count * 3
        indices.reserveCapacity(indices.count + total)
        for i in 0..<total {
            let p = base.advanced(by: i * faces.bytesPerIndex)
            let index = faces.bytesPerIndex == 2
                ? UInt32(p.assumingMemoryBound(to: UInt16.self).pointee)
                : p.assumingMemoryBound(to: UInt32.self).pointee
            indices.append(first + index)
        }
    }
}

/// The see-through box drawn in the camera view.
@MainActor
final class BoxEntity {
    let anchor = AnchorEntity(world: .zero)
    private let fill: ModelEntity
    private var edges: [ModelEntity] = []

    init() {
        var glass = UnlitMaterial(color: UIColor(Theme.accent))
        glass.blending = .transparent(opacity: .init(floatLiteral: 0.16))
        fill = ModelEntity(mesh: .generateBox(size: 1), materials: [glass])
        anchor.addChild(fill)
        let line = UnlitMaterial(color: UIColor(Theme.accent))
        for _ in 0..<12 {
            let edge = ModelEntity(mesh: .generateBox(size: 1), materials: [line])
            edges.append(edge)
            anchor.addChild(edge)
        }
        anchor.isEnabled = false
    }

    func update(_ box: ScanBox?) {
        guard let box else { anchor.isEnabled = false; return }
        anchor.isEnabled = true
        anchor.transform = Transform(scale: .one, rotation: box.rotation, translation: box.center)
        let s = box.size
        fill.transform = Transform(scale: s, rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), translation: SIMD3(0, s.y / 2, 0))
        let t: Float = max(0.003, min(0.012, simd_length(s) * 0.006))
        let w = s.x / 2, h = s.y, d = s.z / 2
        var placed: [(SIMD3<Float>, SIMD3<Float>)] = []
        for y in [Float(0), h] {
            placed.append((SIMD3(0, y, -d), SIMD3(s.x, t, t)))
            placed.append((SIMD3(0, y, d), SIMD3(s.x, t, t)))
            placed.append((SIMD3(-w, y, 0), SIMD3(t, t, s.z)))
            placed.append((SIMD3(w, y, 0), SIMD3(t, t, s.z)))
        }
        for x in [-w, w] {
            for z in [-d, d] { placed.append((SIMD3(x, h / 2, z), SIMD3(t, h, t))) }
        }
        for (edge, spot) in zip(edges, placed) {
            edge.transform = Transform(scale: spot.1, rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), translation: spot.0)
        }
    }
}

struct ARViewContainer: UIViewRepresentable {
    let view: ARView
    func makeUIView(context: Context) -> ARView { view }
    func updateUIView(_ uiView: ARView, context: Context) {}
}

struct LidarScanView: View {
    @StateObject private var model: LidarScanModel
    var onCaptured: (Int) -> Void
    var onCancel: () -> Void
    var onDetailed: (() -> Void)?

    @State private var dragStart: (box: ScanBox, grab: SIMD3<Float>)?
    @State private var pinchStart: ScanBox?
    @State private var dragRejected = false

    init(scan: Scan, store: ScanStore, onCaptured: @escaping (Int) -> Void, onCancel: @escaping () -> Void,
         onDetailed: (() -> Void)?) {
        _model = StateObject(wrappedValue: LidarScanModel(scan: scan, store: store))
        self.onCaptured = onCaptured
        self.onCancel = onCancel
        self.onDetailed = onDetailed
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ARViewContainer(view: model.arView).ignoresSafeArea()
            gestureLayer
            if model.phase == .aim { Reticle().allowsHitTesting(false) }
            VStack(spacing: 10) {
                topBar
                if showsAdvice { AdviceChip(advice: model.advice).transition(.move(edge: .top).combined(with: .opacity)) }
                Spacer()
                bottomPanel
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .preferredColorScheme(.dark)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: model.phase)
        .animation(.easeInOut(duration: 0.2), value: model.advice)
        .onAppear {
            // Give any other camera user a moment to let go.
            Task {
                try? await Task.sleep(for: .milliseconds(350))
                model.start()
            }
        }
        .onDisappear { model.pause() }
    }

    private var showsAdvice: Bool {
        switch model.phase {
        case .capturing, .boxed: true
        case .aim: model.advice.level != .good
        default: false
        }
    }

    // MARK: Gestures

    private var gestureLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                model.select(at: location)
            }
            .gesture(moveGesture)
            .simultaneousGesture(MagnifyGesture().simultaneously(with: RotateGesture()).onChanged { value in
                guard model.phase == .boxed, let current = model.box else { return }
                dragStart = nil
                let start = pinchStart ?? current
                if pinchStart == nil { pinchStart = current }
                var box = start
                // Small dead zones so resting fingers don't nudge the box.
                if let scale = value.first?.magnification, abs(scale - 1) > 0.05 {
                    let eased = scale > 1 ? scale - 0.05 : scale + 0.05
                    box.size = start.size * Float(eased)
                }
                if let angle = value.second?.rotation.radians, abs(angle) > 0.12 {
                    box.yaw = start.yaw - Float(angle > 0 ? angle - 0.12 : angle + 0.12)
                }
                box.clampSize(for: model.scan.mode)
                model.box = box
            }.onEnded { _ in pinchStart = nil })
    }

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 14, coordinateSpace: .local)
            .onChanged { value in
                guard model.phase == .boxed, pinchStart == nil, let box = model.box else { return }
                if dragStart == nil {
                    // Only drags that start on the box move it.
                    guard !dragRejected, model.boxContains(screen: value.startLocation),
                          let grab = model.groundPoint(at: value.startLocation) else { dragRejected = true; return }
                    dragStart = (box, grab)
                }
                guard let start = dragStart, let point = model.groundPoint(at: value.location) else { return }
                var moved = start.box
                var delta = point - start.grab
                // Far away the ground is foreshortened; cap each drag so the box can't fly off.
                let limit: Float = model.scan.mode == .car ? 4 : 1
                if simd_length(delta) > limit { delta = simd_normalize(delta) * limit }
                moved.center = start.box.center + SIMD3(delta.x, 0, delta.z)
                model.box = moved
            }
            .onEnded { _ in dragStart = nil; dragRejected = false }
    }

    // MARK: Chrome

    private var topBar: some View {
        HStack {
            Button {
                model.pause()
                onCancel()
            } label: {
                Image(systemName: "xmark").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 44, height: 44).glassCircle()
            }
            .accessibilityLabel("Cancel scan")
            Spacer()
            if model.phase == .capturing {
                HStack(spacing: 6) {
                    Image(systemName: "camera.fill").font(.system(size: 13, weight: .bold))
                    Text("\(model.photos)").font(Theme.number(17)).monospacedDigit()
                }
                .padding(.horizontal, 14).frame(height: 44)
                .glassCapsule(interactive: false)
            }
        }
    }

    @ViewBuilder
    private var bottomPanel: some View {
        if model.cameraDenied {
            panel {
                Text("Camera is off for Crispy").font(.system(size: 20, weight: .bold, design: .rounded))
                Text("Turn on Camera in Settings so Crispy can scan.").font(.system(size: 15, design: .rounded))
                    .foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.center)
                primaryButton("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
        } else {
            switch model.phase {
            case .starting:
                panel {
                    HStack(spacing: 10) {
                        ProgressView().tint(.white)
                        Text("Starting LiDAR").font(.system(size: 17, weight: .semibold, design: .rounded))
                    }
                    Text(model.startedSlowly
                         ? "\(model.advice.text). Point at the floor and the thing you want to scan."
                         : "Move the phone a little so it can see the room.")
                        .font(.system(size: 15, design: .rounded)).foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                }
            case .aim:
                panel {
                    Label("Tap what you want to scan", systemImage: "hand.tap.fill")
                        .font(.system(size: 19, weight: .bold, design: .rounded))
                    Text(model.scan.mode == .car
                         ? "Stand a few steps back so the whole car is in view, then tap it."
                         : "Stand about an arm's length away, then tap it. Crispy finds its edges for you.")
                        .font(.system(size: 15, design: .rounded)).foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                    if let onDetailed {
                        Button("Try Apple's detailed scanner", action: onDetailed)
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.7))
                            .padding(.top, 2)
                    }
                }
            case .boxed:
                boxPanel
            case .capturing:
                capturingPanel
            case .building(let step):
                panel {
                    HStack(spacing: 10) {
                        ProgressView().tint(.white)
                        Text(step).font(.system(size: 17, weight: .semibold, design: .rounded))
                    }
                    Text("Just a moment. Keep Crispy open.").font(.system(size: 14, design: .rounded))
                        .foregroundStyle(.white.opacity(0.7))
                }
            case .failed(let message):
                panel {
                    Text("Scan stopped").font(Theme.number(22))
                    Text(message).font(.system(size: 15, design: .rounded)).foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                    primaryButton("Try again") { model.retryAfterFailure() }
                }
            }
        }
    }

    private var boxPanel: some View {
        panel {
            Text("Box it in").font(.system(size: 19, weight: .bold, design: .rounded))
            Text("Drag the box to move it, pinch to resize, twist to turn. Or use the sliders.")
                .font(.system(size: 14, design: .rounded)).foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
            if model.box != nil {
                VStack(spacing: 6) {
                    sizeSlider("Width", axis: 0)
                    sizeSlider("Depth", axis: 2)
                    sizeSlider("Height", axis: 1)
                    turnSlider
                }
            }
            HStack(spacing: 10) {
                Button("Pick again") { model.repick() }
                    .buttonStyle(.glass).frame(maxWidth: .infinity)
                    .accessibilityIdentifier("scan.repick")
                primaryButton(model.photos > 0 ? "Keep scanning" : "Start scan") { model.startCapture() }
                    .accessibilityIdentifier("scan.start")
            }
        }
    }

    private var turnSlider: some View {
        let binding = Binding<Float>(
            get: {
                let degrees = (model.box?.yaw ?? 0) * 180 / .pi
                return (degrees.truncatingRemainder(dividingBy: 180) + 180).truncatingRemainder(dividingBy: 180)
            },
            set: { value in
                guard var box = model.box else { return }
                box.yaw = value * .pi / 180
                model.box = box
            })
        return HStack(spacing: 10) {
            Text("Turn").font(.system(size: 13, weight: .semibold, design: .rounded)).frame(width: 52, alignment: .leading)
            Slider(value: binding, in: 0...179)
            Text("\(Int(binding.wrappedValue))°").font(.system(size: 13, weight: .semibold, design: .rounded))
                .monospacedDigit().frame(width: 56, alignment: .trailing)
        }
    }

    private func sizeSlider(_ title: String, axis: Int) -> some View {
        let range = ScanBox.sizeRange(for: model.scan.mode)
        let upper = model.scan.mode == .car ? range.upperBound : 1.5
        let binding = Binding<Float>(
            get: { model.box?.size[axis] ?? range.lowerBound },
            set: { value in
                guard var box = model.box else { return }
                box.size[axis] = value
                model.box = box
            })
        return HStack(spacing: 10) {
            Text(title).font(.system(size: 13, weight: .semibold, design: .rounded)).frame(width: 52, alignment: .leading)
            Slider(value: binding, in: range.lowerBound...upper)
            Text(LengthText.short(binding.wrappedValue)).font(.system(size: 13, weight: .semibold, design: .rounded))
                .monospacedDigit().frame(width: 56, alignment: .trailing)
        }
    }

    private var capturingPanel: some View {
        HStack(alignment: .center, spacing: 16) {
            ZStack {
                CoverageRingView(ring: model.ring, heading: model.azimuth)
                VStack(spacing: 0) {
                    Text("\(model.allLapsDone ? 100 : Int(model.ring.fraction * 100))").font(Theme.number(22)).monospacedDigit()
                    CapsLabel("%")
                }
            }
            .frame(width: 92, height: 92)
            VStack(alignment: .leading, spacing: 6) {
                Text(model.allLapsDone ? "All laps done" : model.lap.title)
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                Text(model.allLapsDone ? "Tap Finish to build your model." : model.lap.hint)
                    .font(.system(size: 14, design: .rounded)).foregroundStyle(.white.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    model.finish(onCaptured: onCaptured)
                } label: {
                    Text(model.canFinish ? "Finish" : "Keep going")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .padding(.horizontal, 18).frame(height: 38)
                }
                .buttonStyle(.glassProminent).tint(Theme.accent)
                .disabled(!model.canFinish)
                .padding(.top, 2)
                Button("Fix the box") { model.adjustBox() }
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.75))
                    .accessibilityIdentifier("scan.fixBox")
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .glassCard(28)
    }

    private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 12, content: content)
            .frame(maxWidth: .infinity)
            .padding(18)
            .glassCard(28)
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 17, weight: .bold, design: .rounded))
                .frame(maxWidth: .infinity).frame(height: 50)
        }
        .buttonStyle(.glassProminent).tint(Theme.accent)
    }
}

#endif

/// Big, color coded hint at the top of the scanner.
struct AdviceChip: View {
    var advice: ScanAdvice

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: advice.symbol).font(.system(size: 15, weight: .bold))
                .foregroundStyle(color)
            Text(advice.text).font(.system(size: 16, weight: .semibold, design: .rounded))
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .glassCapsule(interactive: false)
        .accessibilityIdentifier("scan.advice")
    }

    private var color: Color {
        switch advice.level {
        case .good: .green
        case .warn: .yellow
        case .stop: .red
        }
    }
}

/// Crosshair in the middle while picking.
struct Reticle: View {
    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.85), lineWidth: 2).frame(width: 46, height: 46)
            Circle().fill(.white).frame(width: 6, height: 6)
        }
        .shadow(color: .black.opacity(0.4), radius: 4)
    }
}

enum LengthText {
    static func short(_ meters: Float) -> String {
        meters < 1 ? "\(Int((meters * 100).rounded())) cm" : String(format: "%.2f m", meters)
    }
}
