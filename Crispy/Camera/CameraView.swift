import AVFoundation
import SwiftUI

struct CameraView: View {
    @ObservedObject var camera: CameraController
    var onScan: () -> Void

    @StateObject private var level = LevelMeter()
    @AppStorage("camera.grid") private var showGrid = true
    @AppStorage("camera.level") private var showLevel = true
    @AppStorage("camera.pro") private var pro = false
    @State private var control: ProControl?
    @State private var focusPoint: CGPoint?
    @State private var blink = false
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 12) {
            topBar
            viewfinder
            if pro { ProControlsBar(camera: camera, selection: $control).transition(.move(edge: .bottom).combined(with: .opacity)) }
            Spacer(minLength: 0)
            lensBar
            ModeSwitch(isScan: false, onPhoto: {}, onScan: onScan)
            shutterRow
        }
        .padding(.bottom, 8)
        .background(Theme.background.ignoresSafeArea())
        .overlay(alignment: .top) {
            if let toast = camera.toast {
                ToastView(text: toast)
                    .padding(.top, 60)
                    .task(id: toast) {
                        try? await Task.sleep(for: .seconds(2.6))
                        withAnimation { camera.toast = nil }
                    }
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.86), value: pro)
        .animation(.spring(response: 0.38, dampingFraction: 0.86), value: control)
        .sheet(isPresented: $showSettings) { CameraSettingsView(camera: camera) }
        .onAppear { camera.start(); level.start() }
        .onDisappear { level.stop() }
        .onReceive(NotificationCenter.default.publisher(for: .crispyShutterFired)) { _ in
            blink = true
            withAnimation(.easeOut(duration: 0.22)) { blink = false }
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 10) {
            Menu {
                Picker("Look", selection: $camera.look) {
                    ForEach(Look.allCases) { look in Label(look.title, systemImage: look.symbol).tag(look) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: camera.look.symbol)
                    Text(camera.look.title)
                }
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: 38)
                .glassCapsule()
            }
            .accessibilityIdentifier("lookMenu")

            if let raw = camera.rawLabel {
                Button {
                    camera.keepRAW.toggle()
                    camera.toast = camera.keepRAW ? "Saving a \(raw) copy with each photo" : "\(raw) copy off"
                } label: {
                    Text(raw)
                        .font(Theme.caps(12))
                        .tracking(0.8)
                        .foregroundStyle(camera.keepRAW ? .black : .white)
                        .padding(.horizontal, 12)
                        .frame(height: 38)
                        .background(Capsule().fill(camera.keepRAW ? Theme.accent : .clear))
                        .glassCapsule()
                }
                .accessibilityIdentifier("rawToggle")
            }

            Spacer()

            Button {
                pro.toggle()
                if !pro { control = nil }
            } label: {
                Text("PRO")
                    .font(Theme.caps(12))
                    .tracking(0.8)
                    .foregroundStyle(pro ? .black : .white)
                    .padding(.horizontal, 12)
                    .frame(height: 38)
                    .background(Capsule().fill(pro ? Theme.accent : .clear))
                    .glassCapsule()
            }
            .accessibilityIdentifier("proToggle")

            Button { showSettings = true } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .glassCircle()
            }
            .accessibilityIdentifier("cameraSettings")
            .accessibilityLabel("Camera settings")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    // MARK: Viewfinder

    private var viewfinder: some View {
        ZStack {
            if camera.isAvailable {
                CameraPreview(session: camera.session) { point, devicePoint in
                    camera.focus(at: devicePoint)
                    focusPoint = point
                }
            } else {
                CameraPlaceholder(authorization: camera.authorization)
            }
            if showGrid { GridOverlay().allowsHitTesting(false) }
            if showLevel { LevelLine(roll: level.roll).allowsHitTesting(false) }
            if let focusPoint {
                FocusSquare()
                    .position(focusPoint)
                    .id(focusPoint)
                    .allowsHitTesting(false)
                    .task(id: focusPoint) {
                        try? await Task.sleep(for: .seconds(1.4))
                        withAnimation { self.focusPoint = nil }
                    }
            }
            if pro {
                HistogramView(bins: camera.histogram)
                    .frame(width: 96, height: 44)
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .allowsHitTesting(false)
            }
            Color.black.opacity(blink ? 0.85 : 0).allowsHitTesting(false)
        }
        .aspectRatio(3.0 / 4.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 6)
        .accessibilityIdentifier("viewfinder")
    }

    // MARK: Lenses and shutter

    private var lensBar: some View {
        HStack(spacing: 6) {
            ForEach(camera.lenses.isEmpty ? Self.placeholderLenses : camera.lenses) { option in
                let selected = option.id == camera.lens?.id
                Button {
                    camera.select(option)
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    Text(selected ? "\(option.label)×" : option.label)
                        .font(.system(size: selected ? 14 : 12, weight: .bold, design: .rounded))
                        .foregroundStyle(selected ? Theme.accent : .white)
                        .frame(width: selected ? 44 : 36, height: selected ? 44 : 36)
                        .background(Circle().fill(Color.black.opacity(0.35)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(option.label) times")
            }
        }
        .padding(5)
        .glassCapsule()
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: camera.lens)
    }

    private static let placeholderLenses = [
        LensOption(id: "u", deviceID: "", zoom: 0.5, digitalZoom: 1),
        LensOption(id: "w", deviceID: "", zoom: 1, digitalZoom: 1),
        LensOption(id: "w2", deviceID: "", zoom: 2, digitalZoom: 2),
        LensOption(id: "t", deviceID: "", zoom: 4, digitalZoom: 1),
    ]

    private var shutterRow: some View {
        HStack {
            Button {
                if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
            } label: {
                Group {
                    if let image = camera.lastThumbnail {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Color.white.opacity(0.08)
                    }
                }
                .frame(width: 54, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.hairline))
            }
            .accessibilityLabel("Open Photos")
            .frame(maxWidth: .infinity)

            ShutterButton(isBusy: camera.isCapturing) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                camera.capture()
            }
            .accessibilityIdentifier("shutter")

            Button {
                camera.resetAll()
                control = nil
                camera.toast = "Back to auto"
            } label: {
                VStack(spacing: 3) {
                    Text("A").font(Theme.number(20))
                    CapsLabel("Auto", color: .white.opacity(0.7))
                }
                .foregroundStyle(.white)
                .frame(width: 54, height: 54)
                .glassCircle()
            }
            .opacity(isManual ? 1 : 0.35)
            .disabled(!isManual)
            .accessibilityLabel("Reset to auto")
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 20)
    }

    private var isManual: Bool {
        camera.manualExposure || camera.manualFocus || camera.manualWhiteBalance || camera.bias != 0
    }
}

struct ShutterButton: View {
    var isBusy: Bool
    var action: () -> Void
    @State private var pressed = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(.white, lineWidth: 4).frame(width: 80, height: 80)
                Circle().fill(.white).frame(width: 66, height: 66).scaleEffect(pressed ? 0.88 : 1)
                if isBusy {
                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(Theme.accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .frame(width: 80, height: 80)
                        .modifier(Spin())
                }
            }
        }
        .buttonStyle(PressStyle(pressed: $pressed))
        .accessibilityLabel("Take photo")
    }

    private struct Spin: ViewModifier {
        @State private var angle = 0.0
        func body(content: Content) -> some View {
            content.rotationEffect(.degrees(angle)).onAppear {
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { angle = 360 }
            }
        }
    }

    private struct PressStyle: ButtonStyle {
        @Binding var pressed: Bool
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .onChange(of: configuration.isPressed) { _, value in
                    withAnimation(.spring(response: 0.2, dampingFraction: 0.6)) { pressed = value }
                }
        }
    }
}

struct ModeSwitch: View {
    var isScan: Bool
    var onPhoto: () -> Void
    var onScan: () -> Void

    var body: some View {
        HStack(spacing: 22) {
            item("Photo", selected: !isScan, id: "modePhoto", action: onPhoto)
            item("3D Scan", selected: isScan, id: "modeScan", action: onScan)
        }
        .padding(.vertical, 2)
    }

    private func item(_ title: String, selected: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title.uppercased())
                .font(Theme.caps(13))
                .tracking(1.4)
                .foregroundStyle(selected ? Theme.accent : .white.opacity(0.65))
                .padding(.vertical, 6)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}

struct CameraPlaceholder: View {
    let authorization: AVAuthorizationStatus

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.12), Color(white: 0.05)], startPoint: .top, endPoint: .bottom)
            VStack(spacing: 12) {
                Image(systemName: authorization == .denied ? "video.slash" : "camera.aperture")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.white.opacity(0.7))
                Text(authorization == .denied ? "Crispy needs the camera" : "Camera isn't available here")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                if authorization == .denied {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .buttonStyle(.glassProminent)
                    .tint(Theme.accent)
                }
            }
        }
    }
}

struct GridOverlay: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            for i in 1...2 {
                let x = size.width * CGFloat(i) / 3, y = size.height * CGFloat(i) / 3
                path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: size.height))
                path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(path, with: .color(.white.opacity(0.22)), lineWidth: 0.6)
        }
    }
}

struct LevelLine: View {
    var roll: Double

    var body: some View {
        let degrees = roll * 180 / .pi
        let level = abs(degrees) < 1
        if abs(degrees) < 30 {
            HStack(spacing: 0) {
                Rectangle().frame(width: 40, height: 1.5)
                Spacer().frame(width: 16)
                Rectangle().frame(width: 40, height: 1.5)
            }
            .foregroundStyle(level ? Theme.accent : .white.opacity(0.75))
            .rotationEffect(.degrees(level ? 0 : -degrees))
            .animation(.easeOut(duration: 0.12), value: level)
        }
    }
}

struct FocusSquare: View {
    @State private var settled = false

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .stroke(Theme.accent, lineWidth: 1.5)
            .frame(width: 74, height: 74)
            .scaleEffect(settled ? 1 : 1.35)
            .opacity(settled ? 1 : 0.4)
            .onAppear { withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { settled = true } }
    }
}

struct HistogramView: View {
    var bins: [Float]

    var body: some View {
        Canvas { context, size in
            guard !bins.isEmpty else { return }
            let w = size.width / CGFloat(bins.count)
            var path = Path()
            path.move(to: CGPoint(x: 0, y: size.height))
            for (i, v) in bins.enumerated() {
                path.addLine(to: CGPoint(x: CGFloat(i) * w, y: size.height * (1 - CGFloat(v))))
            }
            path.addLine(to: CGPoint(x: size.width, y: size.height))
            path.closeSubpath()
            context.fill(path, with: .color(.white.opacity(0.75)))
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.black.opacity(0.4)))
    }
}
