import Foundation
import SwiftUI
#if !targetEnvironment(simulator)
import CoreImage
import CoreMotion
import RealityKit
#endif

/// Builds the 3D model from a scan's photos, on the phone.
@MainActor
final class Reconstructor: ObservableObject {
    enum State: Equatable { case idle, running, done, failed(String) }

    @Published private(set) var state: State = .idle
    @Published private(set) var progress: Double = 0
    @Published private(set) var remaining: TimeInterval?
    private var task: Task<Void, Never>?

    /// `fromLidarScan`: the photos come from Crispy's scanner with depth, gravity and the box, read as samples.
    func run(images: URL, checkpoint: URL, output: URL, isArea: Bool, fromLidarScan: Bool = false) {
        guard state != .running else { return }
        state = .running
        progress = 0
        remaining = nil
        #if targetEnvironment(simulator)
        state = .failed("Building models needs an iPhone with LiDAR.")
        #else
        task = Task { [weak self] in
            do {
                var configuration = PhotogrammetrySession.Configuration()
                configuration.checkpointDirectory = checkpoint
                // Area captures have no single object to cut out.
                configuration.isObjectMaskingEnabled = !isArea
                let session: PhotogrammetrySession
                if fromLidarScan {
                    configuration.sampleOrdering = .sequential
                    session = try PhotogrammetrySession(input: try LidarSamples.sequence(folder: images),
                                                        configuration: configuration)
                } else {
                    session = try PhotogrammetrySession(input: images, configuration: configuration)
                }
                try? FileManager.default.removeItem(at: output)
                try session.process(requests: [.modelFile(url: output, detail: .reduced)])
                for try await event in session.outputs {
                    guard let self else { return }
                    switch event {
                    case .requestProgress(_, let fraction):
                        self.progress = fraction
                    case .requestProgressInfo(_, let info):
                        self.remaining = info.estimatedRemainingTime
                    case .requestComplete:
                        self.progress = 1
                    case .requestError(_, let error):
                        self.state = .failed(error.localizedDescription)
                    case .processingComplete:
                        if self.state == .running {
                            self.state = FileManager.default.fileExists(atPath: output.path)
                                ? .done : .failed("The model didn't come out. Try a scan with more photos.")
                        }
                    case .processingCancelled:
                        self.state = .failed("Stopped.")
                    default:
                        break
                    }
                }
            } catch {
                self?.state = .failed(error.localizedDescription)
            }
        }
        #endif
    }

    func cancel() {
        task?.cancel()
        task = nil
        if state == .running { state = .idle }
    }
}

#if !targetEnvironment(simulator)
/// Turns a LiDAR scan's saved photos into photogrammetry samples, one at a time so memory stays low.
enum LidarSamples {
    static func sequence(folder: URL) throws -> some Sequence<PhotogrammetrySample> {
        let data = try Data(contentsOf: folder.appendingPathComponent("keyframes.json"))
        let frames = try JSONDecoder().decode([ScanKeyframe].self, from: data)
        let box = (try? Data(contentsOf: folder.appendingPathComponent("box.json")))
            .flatMap { try? JSONDecoder().decode(ScanBox.self, from: $0) }
        let context = CIContext()
        return frames.enumerated().lazy.compactMap { pair in
            sample(id: pair.offset, frame: pair.element, folder: folder, box: box, context: context)
        }
    }

    static func sample(id: Int, frame: ScanKeyframe, folder: URL, box: ScanBox?, context: CIContext) -> PhotogrammetrySample? {
        guard let image = CIImage(contentsOf: folder.appendingPathComponent(frame.file)) else { return nil }
        let width = Int(image.extent.width), height = Int(image.extent.height)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard let buffer else { return nil }
        context.render(image, to: buffer)
        var sample = PhotogrammetrySample(id: id, image: buffer)
        if let file = frame.depthFile, let w = frame.depthWidth, let h = frame.depthHeight,
           let bytes = try? Data(contentsOf: folder.appendingPathComponent(file)),
           let depth = DepthIO.buffer(bytes, width: w, height: h) {
            sample.depthDataMap = depth
        }
        if let g = frame.gravity { sample.gravity = CMAcceleration(x: Double(g.x), y: Double(g.y), z: Double(g.z)) }
        if let box, let outline = frame.maskOutline(for: box) {
            sample.objectMask = mask(outline, width: width, height: height)
        }
        return sample
    }

    /// White inside the box outline, black elsewhere.
    static func mask(_ outline: [SIMD2<Float>], width: Int, height: Int) -> CVPixelBuffer? {
        var out: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_OneComponent8,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &out)
        guard let out else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        guard let base = CVPixelBufferGetBaseAddress(out),
              let cg = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                 bytesPerRow: CVPixelBufferGetBytesPerRow(out), space: CGColorSpaceCreateDeviceGray(),
                                 bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        cg.setFillColor(gray: 0, alpha: 1)
        cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
        cg.setFillColor(gray: 1, alpha: 1)
        // Bitmap contexts draw with y up from the bottom row.
        let points = outline.map { CGPoint(x: CGFloat($0.x), y: CGFloat(Float(height) - $0.y)) }
        cg.addLines(between: points)
        cg.closePath()
        cg.fillPath()
        return out
    }
}
#endif

struct ReconstructView: View {
    let scan: Scan
    @ObservedObject var store: ScanStore
    var onReady: (Scan) -> Void
    var onClose: () -> Void

    @StateObject private var builder = Reconstructor()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 28) {
            HStack {
                Button { builder.cancel(); onClose() } label: {
                    Image(systemName: "xmark").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 44, height: 44).glassCircle()
                }
                .accessibilityLabel("Close")
                Spacer()
            }
            Spacer()
            ZStack {
                Circle().stroke(Color.white.opacity(0.08), lineWidth: 14)
                Circle()
                    .trim(from: 0, to: max(0.02, builder.progress))
                    .stroke(AngularGradient(colors: [Theme.accent.opacity(0.6), Theme.accent], center: .center),
                            style: StrokeStyle(lineWidth: 14, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeInOut(duration: 0.4), value: builder.progress)
                VStack(spacing: 4) {
                    Text("\(Int(builder.progress * 100))").font(Theme.number(64)).monospacedDigit()
                        .contentTransition(.numericText())
                    CapsLabel("Percent")
                }
            }
            .frame(width: 230, height: 230)

            VStack(spacing: 8) {
                Text(title).font(.system(size: 22, weight: .bold, design: .rounded))
                Text(subtitle).font(.system(size: 15, design: .rounded)).foregroundStyle(Theme.secondaryText)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 30)
            if case .failed = builder.state {
                Button {
                    start()
                } label: {
                    Text("Try again").font(.system(size: 17, weight: .bold, design: .rounded))
                        .padding(.horizontal, 30).frame(height: 50)
                }
                .buttonStyle(.glassProminent).tint(Theme.accent)
                if hasQuickModel {
                    Button("Use the quick LiDAR model") { useQuickModel() }
                        .buttonStyle(.glass)
                        .accessibilityIdentifier("build.quick")
                }
            }
            Spacer()
        }
        .padding(16)
        .background(Theme.background.ignoresSafeArea())
        .onAppear(perform: start)
        .onChange(of: builder.state) { _, state in
            var updated = scan
            switch state {
            case .done:
                updated.status = .ready
                updated.failure = nil
                store.save(updated)
                onReady(updated)
            case .failed(let message):
                updated.status = .failed
                updated.failure = message
                store.save(updated)
            default:
                break
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // iOS stops heavy work in the background; resume from the checkpoint when back.
            if phase == .active, case .failed = builder.state { start() }
        }
    }

    private var title: String {
        switch builder.state {
        case .failed: "Build stopped"
        case .done: "Ready"
        default: scan.mode == .car ? "Building your car" : "Building your model"
        }
    }

    private var subtitle: String {
        if case .failed(let message) = builder.state { return message }
        if let remaining = builder.remaining, remaining > 0 {
            let minutes = Int((remaining / 60).rounded(.up))
            return "About \(minutes) min left. Keep Crispy open."
        }
        return "This runs on your phone and takes a few minutes. Keep Crispy open."
    }

    private func start() {
        var updated = scan
        updated.status = .building
        store.save(updated)
        builder.run(images: store.imagesFolder(for: scan), checkpoint: store.checkpointFolder(for: scan),
                    output: store.modelURL(for: scan), isArea: scan.mode == .car,
                    fromLidarScan: store.isLidarCapture(scan))
    }

    private var hasQuickModel: Bool { FileManager.default.fileExists(atPath: store.lidarModelURL(for: scan).path) }

    private func useQuickModel() {
        let output = store.modelURL(for: scan)
        try? FileManager.default.removeItem(at: output)
        guard (try? FileManager.default.copyItem(at: store.lidarModelURL(for: scan), to: output)) != nil else { return }
        var updated = scan
        updated.status = .ready
        updated.failure = nil
        store.save(updated)
        onReady(updated)
    }
}
