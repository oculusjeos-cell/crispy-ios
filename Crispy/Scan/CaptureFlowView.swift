import SwiftUI
#if !targetEnvironment(simulator)
import ARKit
import RealityKit
#endif

enum CaptureSupport {
    /// Crispy's LiDAR scanner works on any iPhone with LiDAR.
    @MainActor static var isSupported: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) || hasAppleCapture
        #endif
    }

    /// Apple's Object Capture, used for the optional detailed mode.
    @MainActor static var hasAppleCapture: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        ObjectCaptureSession.isSupported && PhotogrammetrySession.isSupported
        #endif
    }
}

enum CarLap: Int, CaseIterable {
    case low = 1, middle, high

    var title: String {
        switch self {
        case .low: "Lap 1 · Low"
        case .middle: "Lap 2 · Waist height"
        case .high: "Lap 3 · Up high"
        }
    }

    var hint: String {
        switch self {
        case .low: "Crouch and walk slowly around the car. Keep the wheels and bumpers in view."
        case .middle: "Stand up and walk around again with the phone at your waist."
        case .high: "Hold the phone above your head and tilt it down so the roof and glass show."
        }
    }
}

#if !targetEnvironment(simulator)

@MainActor
final class CaptureModel: ObservableObject {
    enum Phase: Equatable {
        case starting, ready, detecting, capturing, passDone, finishing, done, failed(String)
    }

    let scan: Scan
    let imagesFolder: URL
    let checkpointFolder: URL
    @Published private(set) var session: ObjectCaptureSession?
    @Published private(set) var phase: Phase = .starting
    @Published private(set) var shots = 0
    @Published private(set) var feedback: String?
    @Published var ring = CoverageRing()
    @Published var lap: CarLap = .low
    @Published private(set) var stalled = false
    let heading = HeadingTracker()
    private var tasks: [Task<Void, Never>] = []

    init(scan: Scan, imagesFolder: URL, checkpointFolder: URL) {
        self.scan = scan
        self.imagesFolder = imagesFolder
        self.checkpointFolder = checkpointFolder
    }

    var maxShots: Int { session?.maximumNumberOfInputImages ?? 250 }
    var canFinish: Bool { shots >= (scan.mode == .car ? 40 : 20) }

    func start() {
        guard session == nil else { return }
        let session = ObjectCaptureSession()
        var configuration = ObjectCaptureSession.Configuration()
        configuration.checkpointDirectory = checkpointFolder
        configuration.isOverCaptureEnabled = false
        session.start(imagesDirectory: imagesFolder, configuration: configuration)
        self.session = session
        heading.start()
        // The update streams don't replay the current value, so a quick start can be missed. Read it directly too.
        handle(session.state)
        tasks.append(Task { [weak self] in
            for _ in 0..<600 {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, let session = self.session else { return }
                self.handle(session.state)
                if self.feedback == nil, !session.feedback.isEmpty { self.feedback = Self.message(for: session.feedback) }
            }
        })
        // Some newer iPhones never get Apple's scanner past starting. Don't leave people staring at a spinner.
        tasks.append(Task { [weak self] in
            try? await Task.sleep(for: .seconds(9))
            guard let self, self.phase == .starting else { return }
            self.stalled = true
        })

        tasks.append(Task { [weak self] in
            for await state in session.stateUpdates { self?.handle(state) }
        })
        tasks.append(Task { [weak self] in
            for await count in session.numberOfShotsTakenUpdates { self?.shotTaken(count) }
        })
        tasks.append(Task { [weak self] in
            for await done in session.userCompletedScanPassUpdates where done {
                if self?.scan.mode == .object { self?.phase = .passDone }
            }
        })
        tasks.append(Task { [weak self] in
            for await set in session.feedbackUpdates { self?.feedback = Self.message(for: set) }
        })
    }

    private func handle(_ state: ObjectCaptureSession.CaptureState) {
        if case .failed = phase { return }
        if phase == .done { return }
        switch state {
        case .initializing: if phase != .starting { phase = .starting }
        case .ready: if phase != .ready { phase = .ready }
        case .detecting: if phase != .detecting { phase = .detecting }
        case .capturing: if phase != .passDone && phase != .capturing { phase = .capturing }
        case .finishing: if phase != .finishing { phase = .finishing }
        case .completed:
            phase = .done
            stopTracking()
        case .failed(let error):
            phase = .failed(error.localizedDescription)
            stopTracking()
        @unknown default: break
        }
    }

    private func shotTaken(_ count: Int) {
        guard count > shots else { shots = count; return }
        shots = count
        guard scan.mode == .car else { return }
        ring.mark(azimuth: heading.azimuth)
        if ring.isComplete, let next = CarLap(rawValue: lap.rawValue + 1) {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            withAnimation(.spring) {
                lap = next
                ring.reset()
            }
        }
    }

    /// Object mode: find the object first. Car mode skips the box and captures the whole area.
    func primaryAction() {
        guard let session else { return }
        switch phase {
        case .ready:
            if scan.mode == .car {
                _ = session.startCapturing()
            } else {
                _ = session.startDetecting()
            }
        case .detecting:
            _ = session.startCapturing()
        default:
            break
        }
    }

    func anotherPass(flip: Bool) {
        guard let session else { return }
        if flip { session.beginNewScanPassAfterFlip() } else { session.beginNewScanPass() }
        phase = .capturing
    }

    func finish() {
        session?.finish()
        phase = .finishing
    }

    func cancel() {
        session?.cancel()
        stopTracking()
    }

    /// The capture session must be gone before reconstruction starts.
    func release() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        session = nil
    }

    private func stopTracking() { heading.stop() }

    static func message(for set: Set<ObjectCaptureSession.Feedback>) -> String? {
        for item in set {
            switch item {
            case .objectTooClose: return "Step back a little"
            case .objectTooFar: return "Move closer"
            case .movingTooFast: return "Slow down"
            case .environmentLowLight: return "More light helps"
            case .environmentTooDark: return "Too dark to scan"
            case .outOfFieldOfView: return "Keep it in the frame"
            case .objectNotFlippable: return "This one shouldn't be flipped"
            case .overCapturing: return "Plenty of photos here, keep moving"
            case .objectNotDetected: return "Point at the object"
            @unknown default: continue
            }
        }
        return nil
    }
}

/// Picks the scanner. Crispy's LiDAR scanner is the default; Apple's Object Capture is the optional detailed mode
/// and falls back to LiDAR when it can't start.
struct CaptureFlowView: View {
    let scan: Scan
    let store: ScanStore
    /// Apple capture: photos are saved and still need building.
    var onDone: (_ photoCount: Int) -> Void
    /// LiDAR capture: photos, depth and a quick LiDAR model are saved; the photo build comes next.
    var onCaptured: (_ photoCount: Int) -> Void
    var onCancel: () -> Void

    @State private var detailed = false
    @State private var notice: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if detailed {
                AppleCaptureView(scan: scan, store: store, onDone: onDone, onCancel: onCancel) { reason in
                    notice = reason
                    detailed = false
                }
                .transition(.opacity)
            } else {
                LidarScanView(scan: scan, store: store, onCaptured: onCaptured, onCancel: onCancel,
                              onDetailed: CaptureSupport.hasAppleCapture && scan.mode == .object ? { detailed = true } : nil)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .top) {
            if let notice {
                ToastView(text: notice).padding(.top, 64)
                    .task(id: notice) {
                        try? await Task.sleep(for: .seconds(4))
                        withAnimation { self.notice = nil }
                    }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: detailed)
    }
}

struct AppleCaptureView: View {
    @StateObject private var model: CaptureModel
    @ObservedObject private var heading: HeadingTracker
    var onDone: (_ photoCount: Int) -> Void
    var onCancel: () -> Void
    var onUnavailable: (String) -> Void

    init(scan: Scan, store: ScanStore, onDone: @escaping (Int) -> Void, onCancel: @escaping () -> Void,
         onUnavailable: @escaping (String) -> Void) {
        let model = CaptureModel(scan: scan, imagesFolder: store.imagesFolder(for: scan),
                                 checkpointFolder: store.checkpointFolder(for: scan))
        _model = StateObject(wrappedValue: model)
        _heading = ObservedObject(wrappedValue: model.heading)
        self.onDone = onDone
        self.onCancel = onCancel
        self.onUnavailable = onUnavailable
    }

    private func fallBack(_ reason: String) {
        model.cancel()
        model.release()
        onUnavailable(reason)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let session = model.session {
                if model.scan.mode == .car {
                    ObjectCaptureView(session: session).hideObjectReticle(true).ignoresSafeArea()
                } else {
                    ObjectCaptureView(session: session).ignoresSafeArea()
                }
            }
            VStack(spacing: 0) {
                topBar
                if let feedback = model.feedback, [.ready, .detecting, .capturing].contains(model.phase) {
                    Text(feedback)
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .glassCapsule(interactive: false)
                        .padding(.top, 10)
                        .transition(.opacity)
                }
                Spacer()
                bottomPanel
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .preferredColorScheme(.dark)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: model.phase)
        .animation(.easeInOut(duration: 0.2), value: model.feedback)
        .onAppear {
            // Let the LiDAR scanner's camera session wind down first.
            Task {
                try? await Task.sleep(for: .milliseconds(400))
                model.start()
            }
        }
        .onChange(of: model.stalled) { _, stalled in
            if stalled { fallBack("Apple's detailed scanner wouldn't start on this iPhone. Back to the LiDAR scanner.") }
        }
        .onChange(of: model.phase) { _, phase in
            if phase == .done {
                let count = model.shots
                model.release()
                onDone(count)
            }
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                model.cancel()
                model.release()
                onCancel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .glassCircle()
            }
            .accessibilityLabel("Cancel scan")
            Spacer()
            if model.phase == .capturing || model.phase == .passDone {
                HStack(spacing: 6) {
                    Text("\(model.shots)").font(Theme.number(17)).monospacedDigit()
                    Text("/ \(model.maxShots)").font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .padding(.horizontal, 14)
                .frame(height: 44)
                .glassCapsule(interactive: false)
            }
        }
    }

    @ViewBuilder
    private var bottomPanel: some View {
        switch model.phase {
        case .starting, .finishing:
            HStack(spacing: 10) {
                ProgressView().tint(.white)
                Text(model.phase == .starting ? "Starting Apple's scanner" : "Saving photos")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
            }
            .padding(.horizontal, 20).frame(height: 54)
            .glassCapsule(interactive: false)
        case .ready, .detecting:
            VStack(spacing: 14) {
                Text(model.scan.mode == .car
                     ? "Stand a few steps from a corner of the car. You'll walk three slow laps."
                     : model.phase == .ready
                        ? "Point at the object so it sits in the middle."
                        : "Drag the box edges to fit the object.")
                    .font(.system(size: 16, weight: .medium, design: .rounded))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                Button {
                    model.primaryAction()
                } label: {
                    Text(model.scan.mode == .object && model.phase == .ready ? "Continue" : "Start scan")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .frame(maxWidth: .infinity).frame(height: 52)
                }
                .buttonStyle(.glassProminent)
                .tint(Theme.accent)
            }
            .padding(18)
            .glassCard(28)
        case .capturing:
            capturingPanel
        case .passDone:
            VStack(spacing: 10) {
                Text("Pass done").font(Theme.number(24))
                Text("Another pass from higher or lower fills in detail. Flip it over to get the bottom.")
                    .font(.system(size: 15, design: .rounded)).foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    Button("Another pass") { model.anotherPass(flip: false) }
                        .buttonStyle(.glass).frame(maxWidth: .infinity)
                    Button("Flip it") { model.anotherPass(flip: true) }
                        .buttonStyle(.glass).frame(maxWidth: .infinity)
                }
                Button {
                    model.finish()
                } label: {
                    Text("Finish").font(.system(size: 17, weight: .bold, design: .rounded))
                        .frame(maxWidth: .infinity).frame(height: 50)
                }
                .buttonStyle(.glassProminent).tint(Theme.accent)
            }
            .padding(18)
            .glassCard(28)
        case .done:
            EmptyView()
        case .failed(let message):
            VStack(spacing: 12) {
                Text("Scan stopped").font(Theme.number(22))
                Text(message).font(.system(size: 15, design: .rounded)).foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                Button("Use the LiDAR scanner") { fallBack("Switched to the LiDAR scanner.") }
                    .buttonStyle(.glassProminent).tint(Theme.accent)
                Button("Close") { model.release(); onCancel() }.buttonStyle(.glass)
            }
            .padding(18)
            .glassCard(28)
        }
    }

    private var capturingPanel: some View {
        HStack(alignment: .center, spacing: 16) {
            if model.scan.mode == .car {
                ZStack {
                    CoverageRingView(ring: model.ring, heading: heading.azimuth)
                    VStack(spacing: 0) {
                        Text("\(Int(model.ring.fraction * 100))").font(Theme.number(22)).monospacedDigit()
                        CapsLabel("%")
                    }
                }
                .frame(width: 92, height: 92)
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.lap.title).font(.system(size: 17, weight: .bold, design: .rounded))
                    Text(model.lap.hint).font(.system(size: 14, design: .rounded)).foregroundStyle(.white.opacity(0.75))
                        .fixedSize(horizontal: false, vertical: true)
                    finishButton
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Walk slowly around it").font(.system(size: 17, weight: .bold, design: .rounded))
                    Text("Fill the ring at the bottom of the box.").font(.system(size: 14, design: .rounded))
                        .foregroundStyle(.white.opacity(0.75))
                    finishButton
                }
                Spacer(minLength: 0)
            }
        }
        .padding(16)
        .glassCard(28)
    }

    private var finishButton: some View {
        Button {
            model.finish()
        } label: {
            Text(model.canFinish ? "Finish" : "Keep going")
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .padding(.horizontal, 18).frame(height: 38)
        }
        .buttonStyle(.glassProminent)
        .tint(Theme.accent)
        .disabled(!model.canFinish)
        .padding(.top, 2)
    }
}

#endif
