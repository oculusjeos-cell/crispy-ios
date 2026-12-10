import AVFoundation
import SwiftUI

struct CameraView: View {
    @ObservedObject var camera: CameraController
    var onScan: () -> Void

    @StateObject private var level = LevelMeter()
    @AppStorage("camera.pro") private var pro = false
    @State private var control: ProControl?
    @State private var focusPoint: CGPoint?
    @State private var focusTouch = 0
    @State private var viewfinderSize: CGSize = .zero
    @State private var dragStartBias: Float?
    @State private var showEV = false
    @State private var pinchStart: CGFloat?
    @State private var showZoom = false
    @State private var countdown: Int?
    @State private var countdownTask: Task<Void, Never>?
    @State private var blink = false
    @State private var showSettings = false
    @State private var showLookPanel = false

    private var settings: CameraSettings { camera.settings }
    private var isVideo: Bool { camera.mode == .video }

    var body: some View {
        GeometryReader { geo in screen(geo) }
        .statusBarHidden(true)
        .background(Color.black.ignoresSafeArea())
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
        .animation(.spring(response: 0.42, dampingFraction: 0.84), value: camera.mode)
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: camera.isRecording)
        .sheet(isPresented: $showSettings) { CameraSettingsView(camera: camera) }
        .onAppear { camera.start(); level.start(); updatePeaking() }
        .onDisappear { level.stop(); countdownTask?.cancel() }
        .onChange(of: control) { _, _ in updatePeaking() }
        .onChange(of: camera.manualFocus) { _, _ in updatePeaking() }
        .onChange(of: camera.settings.peaking) { _, _ in updatePeaking() }
        .onChange(of: camera.focusResetCount) { _, _ in withAnimation { focusPoint = nil } }
        .onReceive(NotificationCenter.default.publisher(for: .crispyShutterFired)) { _ in
            blink = true
            withAnimation(.easeOut(duration: 0.12)) { blink = false }
        }
    }

    private func screen(_ geo: GeometryProxy) -> some View {
        let width: CGFloat = geo.size.width
        let topInset: CGFloat = geo.safeAreaInsets.top
        let bottomInset: CGFloat = max(geo.safeAreaInsets.bottom, 12)
        // Photo: a 3:4 frame right under the top bar, edge to edge. Video: 9:16 from the top.
        let frameTop: CGFloat = isVideo ? topInset : topInset + 48
        let frameHeight: CGFloat = width * (isVideo ? 16.0 / 9.0 : 4.0 / 3.0)
        let fullHeight: CGFloat = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
        let lensBottom: CGFloat = isVideo ? fullHeight - bottomInset - 150 : frameTop + frameHeight - 12
        return ZStack(alignment: .top) {
            Color.black
            if camera.isAvailable {
                // The scene shows through the bars, softly, like looking past the frame.
                BackdropLayer(camera: camera, placement: CGRect(x: 0, y: frameTop, width: width, height: frameHeight))
                    .frame(width: width, height: fullHeight)
                    .overlay(Color.black.opacity(0.42))
                    .allowsHitTesting(false)
            }
            viewfinder
                .frame(width: width, height: frameHeight)
                .offset(y: frameTop)
            VStack(spacing: 0) {
                topBar
                    .frame(height: 48)
                    .padding(.top, topInset)
                    .background(LinearGradient(colors: [.black.opacity(isVideo ? 0.45 : 0.2), .clear], startPoint: .top, endPoint: .bottom))
                Spacer(minLength: 0)
                bottomControls
                    .padding(.top, 12)
                    .padding(.bottom, bottomInset)
                    .frame(maxWidth: .infinity)
                    .background(LinearGradient(colors: [.clear, .black.opacity(isVideo ? 0.45 : 0.2)], startPoint: .top, endPoint: .bottom))
            }
            .frame(height: fullHeight)
            // Lenses float on the bottom edge of the picture; pro controls sit just above them.
            VStack(spacing: 10) {
                if pro { ProControlsBar(camera: camera, selection: $control).transition(.move(edge: .bottom).combined(with: .opacity)) }
                lensBar
            }
            .frame(maxWidth: .infinity)
            .frame(height: lensBottom, alignment: .bottom)
        }
        .ignoresSafeArea()
    }

    private var bottomControls: some View {
        VStack(spacing: 14) {
            ModeSwitch(selected: isVideo ? .video : .photo) { tab in
                switch tab {
                case .scan: onScan()
                case .photo: camera.setMode(.photo)
                case .video:
                    camera.setMode(.video)
                    if settings.recordAudio { camera.requestMicrophoneIfNeeded() }
                }
            }
            shutterRow
        }
    }

    private func updatePeaking() {
        camera.wantsPeaking = settings.peaking && (camera.manualFocus || control == .focus)
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 4) {
            if camera.isRecording, let start = camera.recordingStarted {
                Spacer()
                RecordingClock(start: start)
                Spacer()
            } else {
                if camera.hasFlash || !camera.isAvailable {
                    RoundIcon(symbol: isVideo ? (settings.flash == .on ? "flashlight.on.fill" : "flashlight.off.fill") : settings.flash.symbol,
                              active: settings.flash != .off, label: "Flash") {
                        camera.settings.flash = isVideo ? (settings.flash == .on ? .off : .on) : settings.flash.next
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                    .accessibilityIdentifier("flash")
                }
                if !isVideo {
                    RoundIcon(symbol: "timer", active: settings.timer > 0,
                              badge: settings.timer > 0 ? "\(settings.timer)" : nil, label: "Timer") {
                        let all = CameraSettings.timers
                        let i = all.firstIndex(of: settings.timer) ?? 0
                        camera.settings.timer = all[(i + 1) % all.count]
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                    .accessibilityIdentifier("timer")
                }
                Spacer(minLength: 0)
                if isVideo { VideoFormatMenu(camera: camera) } else { PhotoFormatMenu(camera: camera) }
                Spacer(minLength: 0)

                Button {
                    pro.toggle()
                    if !pro { control = nil }
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    Text("PRO")
                        .font(.system(size: 11, weight: .heavy, design: .rounded))
                        .tracking(0.8)
                        .foregroundStyle(pro ? .black : .white.opacity(0.9))
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .background(Capsule().fill(pro ? Theme.accent : .clear))
                        .overlay(Capsule().stroke(pro ? .clear : .white.opacity(0.7), lineWidth: 1.2))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("proToggle")

                Button { showSettings = true } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("cameraSettings")
                .accessibilityLabel("Camera settings")
            }
        }
        .padding(.horizontal, 12)
    }

    // MARK: Viewfinder

    private var viewfinder: some View {
        ZStack {
            if camera.isAvailable {
                CameraPreview(session: camera.session, gestures: gestures)
                LiveLookLayer(camera: camera).allowsHitTesting(false)
            } else {
                CameraPlaceholder(authorization: camera.authorization)
            }
            if let overlay = camera.overlay {
                Image(decorative: overlay, scale: 1)
                    .resizable()
                    .interpolation(.none)
                    .scaledToFill()
                    .allowsHitTesting(false)
                    .blendMode(.screen)
            }
            if settings.grid { GridOverlay().allowsHitTesting(false) }
            if settings.level { LevelLine(roll: level.roll).allowsHitTesting(false) }
            if let point = focusPoint ?? (showEV ? CGPoint(x: viewfinderSize.width / 2, y: viewfinderSize.height / 2) : nil) {
                FocusReticle(bias: camera.bias, range: camera.biasRange, locked: camera.aeafLocked,
                             showSun: showEV || camera.bias != 0 || camera.aeafLocked)
                    .position(point)
                    .id(focusTouch)
                    .allowsHitTesting(false)
                    .task(id: "\(focusTouch)-\(showEV)-\(camera.aeafLocked)") {
                        guard !camera.aeafLocked, !showEV else { return }
                        try? await Task.sleep(for: .seconds(2.2))
                        if !Task.isCancelled { withAnimation(.easeOut(duration: 0.3)) { focusPoint = nil } }
                    }
            }
            VStack {
                HStack(alignment: .top) {
                    if pro && settings.histogram {
                        HistogramView(bins: camera.histogram).frame(width: 96, height: 44)
                    }
                    Spacer()
                }
                Spacer()
            }
            .padding(10)
            .allowsHitTesting(false)
            statusBadge
            if !isVideo && settings.format == .crispy {
                SmartBadge(scene: camera.scene, on: settings.smart, enhanced: settings.enhanced) {
                    showLookPanel = true
                    UISelectionFeedbackGenerator().selectionChanged()
                }
                .popover(isPresented: $showLookPanel, arrowEdge: .top) {
                    LookPanel(camera: camera).presentationCompactAdaptation(.popover)
                }
                // Top right, clear of the lens row and the pro dials at the bottom.
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.horizontal, 12)
                .padding(.top, isVideo ? 52 : 0)
            }
            if showZoom {
                Text(zoomText)
                    .font(Theme.number(22))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .glassCapsule(interactive: false)
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
            if let progress = camera.nightProgress {
                NightHoldView(progress: progress)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    .allowsHitTesting(false)
            }
            if let countdown {
                Text("\(countdown)")
                    .font(.system(size: 120, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.5), radius: 12)
                    .id(countdown)
                    .transition(.scale(scale: 1.6).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
            Color.black.opacity(blink ? 0.45 : 0).allowsHitTesting(false)
        }
        .background(GeometryReader { geo in
            Color.clear.onAppear { viewfinderSize = geo.size }.onChange(of: geo.size) { _, s in viewfinderSize = s }
        })
        .clipped()
        // A container, so the buttons inside keep their own identifiers.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("viewfinder")
    }

    private var gestures: ViewfinderGestures {
        ViewfinderGestures(
            onTap: { point, device in
                camera.focus(at: device, lock: false)
                focusTouch += 1
                withAnimation(.spring(response: 0.25, dampingFraction: 0.7)) { focusPoint = point }
                UISelectionFeedbackGenerator().selectionChanged()
            },
            onHold: { point, device in
                camera.focus(at: device, lock: true)
                focusTouch += 1
                withAnimation(.spring(response: 0.25, dampingFraction: 0.6)) { focusPoint = point }
                UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
            },
            onDrag: { dy in
                guard let dy else {
                    dragStartBias = nil
                    withAnimation(.easeOut(duration: 0.25)) { showEV = false }
                    return
                }
                let start = dragStartBias ?? camera.bias
                if dragStartBias == nil {
                    dragStartBias = start
                    withAnimation(.easeOut(duration: 0.15)) { showEV = true }
                }
                let next = (ExposureMath.bias(start: start, dragY: dy, range: camera.biasRange) * 10).rounded() / 10
                if Int((next * 3).rounded()) != Int((camera.bias * 3).rounded()) {
                    UISelectionFeedbackGenerator().selectionChanged()
                }
                if next != camera.bias { camera.setBias(next) }
            },
            onPinch: { scale in
                guard let scale else {
                    pinchStart = nil
                    withAnimation(.easeOut(duration: 0.4).delay(0.5)) { showZoom = false }
                    return
                }
                let start = pinchStart ?? camera.zoomFactor
                if pinchStart == nil {
                    pinchStart = start
                    withAnimation(.spring(response: 0.25)) { showZoom = true }
                }
                camera.setZoom(ExposureMath.zoom(start: start, scale: scale, range: camera.zoomRange))
            })
    }

    private var zoomText: String {
        let lensZoom = (camera.lens?.zoom ?? 1) / Double(camera.lens?.digitalZoom ?? 1)
        let z = lensZoom * Double(camera.zoomFactor)
        return z < 10 ? String(format: "%.1f×", z) : String(format: "%.0f×", z)
    }

    @ViewBuilder
    private var statusBadge: some View {
        VStack {
            if camera.aeafLocked {
                Text("AE/AF LOCK")
                    .font(Theme.caps(11))
                    .tracking(1.2)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(Capsule().fill(Theme.accent))
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else if isManual {
                Button {
                    camera.resetAll()
                    control = nil
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: {
                    HStack(spacing: 5) {
                        Text("MANUAL").font(Theme.caps(11)).tracking(1.2)
                        Image(systemName: "xmark").font(.system(size: 9, weight: .heavy))
                    }
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .glassCapsule()
                }
                .accessibilityIdentifier("resetAuto")
                .accessibilityLabel("Back to auto")
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer()
        }
        .padding(.top, 10)
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: camera.aeafLocked)
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isManual)
    }

    private var isManual: Bool {
        camera.manualExposure || camera.manualFocus || camera.manualWhiteBalance || camera.bias != 0
    }

    // MARK: Lenses and shutter

    private var lensBar: some View {
        HStack(spacing: 6) {
            ForEach(camera.lenses.isEmpty ? Self.placeholderLenses : camera.lenses) { option in
                let selected = option.id == camera.lens?.id
                let zoomed = selected && abs(camera.zoomFactor - option.digitalZoom) > 0.05
                Button {
                    camera.select(option)
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    Text(zoomed ? zoomText : selected ? "\(option.label)×" : option.label)
                        .font(.system(size: selected ? 13 : 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(selected ? Theme.accent : .white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .frame(width: selected ? 38 : 30, height: selected ? 38 : 30)
                        .background(Circle().fill(Color.black.opacity(selected ? 0.5 : 0.3)))
                        .frame(width: 42, height: 42)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(option.label) times")
            }
        }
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
                .frame(width: 46, height: 46)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(.white.opacity(0.25), lineWidth: 1))
                .overlay(alignment: .bottomTrailing) {
                    if camera.developing > 0 {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                            .padding(3)
                            .background(Circle().fill(Color.black.opacity(0.55)))
                            .offset(x: 5, y: 5)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(.easeOut(duration: 0.2), value: camera.developing > 0)
            }
            .accessibilityLabel("Open Photos")
            .frame(maxWidth: .infinity)
            .opacity(camera.isRecording ? 0 : 1)

            if isVideo {
                RecordButton(isRecording: camera.isRecording) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    camera.toggleRecording()
                }
                .accessibilityIdentifier("record")
            } else {
                ShutterButton(isBusy: camera.isCapturing || camera.developing >= CameraController.maxDeveloping,
                              isCounting: countdown != nil) { shoot() }
                    .accessibilityIdentifier("shutter")
            }

            Button {
                camera.flip()
                UISelectionFeedbackGenerator().selectionChanged()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white)
                    .rotationEffect(.degrees(camera.isFront ? 180 : 0))
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(.white.opacity(0.12)))
            }
            .accessibilityIdentifier("flip")
            .accessibilityLabel("Switch camera")
            .frame(maxWidth: .infinity)
            .opacity(camera.isRecording ? 0 : 1)
            .disabled(camera.isRecording)
            .animation(.spring(response: 0.4, dampingFraction: 0.7), value: camera.isFront)
        }
        .padding(.horizontal, 20)
    }

    private func shoot() {
        if countdown != nil {
            countdownTask?.cancel()
            withAnimation { countdown = nil }
            return
        }
        guard settings.timer > 0 else {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            camera.capture()
            return
        }
        let seconds = settings.timer
        countdownTask = Task { @MainActor in
            for n in stride(from: seconds, to: 0, by: -1) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { countdown = n }
                UISelectionFeedbackGenerator().selectionChanged()
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            withAnimation { countdown = nil }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            camera.capture()
        }
    }
}

// MARK: Top bar pieces

struct RoundIcon: View {
    var symbol: String
    var active: Bool
    var badge: String? = nil
    var label: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(active ? Theme.accent : .white)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                if let badge {
                    Text(badge)
                        .font(.system(size: 9, weight: .heavy, design: .rounded))
                        .foregroundStyle(.black)
                        .frame(minWidth: 15, minHeight: 15)
                        .background(Circle().fill(Theme.accent))
                        .offset(x: -4, y: 6)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct FormatChip: View {
    var title: String
    var detail: String
    var symbol: String?

    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).font(.system(size: 11, weight: .bold)) }
            Text(title).font(.system(size: 12, weight: .bold, design: .rounded)).tracking(0.8)
            Text(detail).font(.system(size: 12, weight: .medium, design: .rounded)).foregroundStyle(.white.opacity(0.55))
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.white.opacity(0.5))
        }
        .lineLimit(1)
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .frame(height: 44)
        .contentShape(Rectangle())
    }
}

struct PhotoFormatMenu: View {
    @ObservedObject var camera: CameraController

    private var formats: [PhotoFormat] {
        PhotoFormat.allCases.filter { f in
            guard camera.isAvailable else { return true }
            switch f {
            case .proRAW: return camera.hasProRAW
            case .bayerRAW: return camera.hasBayerRAW
            default: return true
            }
        }
    }

    private var megapixelText: String {
        let mp = camera.settings.megapixels
        if mp > 0 { return "\(mp)MP" }
        if camera.settings.format == .crispy { return "\(camera.tuning.developMegapixels)MP" }
        return camera.megapixelOptions.last.map { "\($0)MP" } ?? "MAX"
    }

    var body: some View {
        Menu {
            Picker("Format", selection: $camera.settings.format) {
                ForEach(formats) { f in
                    Text(f.title).tag(f)
                }
            }
            if camera.settings.format == .crispy {
                Picker("Look", selection: $camera.look) {
                    ForEach(Look.allCases) { look in Label(look.title, systemImage: look.symbol).tag(look) }
                }
                .pickerStyle(.menu)
                Toggle("Keep a RAW copy", isOn: $camera.settings.keepRAW)
            }
            if camera.settings.format != .bayerRAW {
                Picker("Resolution", selection: $camera.settings.megapixels) {
                    Text(camera.settings.format == .crispy
                         ? "Auto (\(camera.tuning.developMegapixels) MP)"
                         : "Max\(camera.megapixelOptions.last.map { " (\($0) MP)" } ?? "")").tag(0)
                    ForEach(camera.megapixelOptions.reversed(), id: \.self) { mp in Text("\(mp) MP").tag(mp) }
                }
                .pickerStyle(.menu)
            }
        } label: {
            FormatChip(title: camera.settings.format.short,
                       detail: camera.settings.format == .bayerRAW ? "12MP" : megapixelText,
                       symbol: camera.settings.format == .crispy ? camera.look.symbol : nil)
        }
        .accessibilityIdentifier("formatMenu")
    }
}

struct VideoFormatMenu: View {
    @ObservedObject var camera: CameraController

    var body: some View {
        let s = camera.settings
        Menu {
            Picker("Resolution", selection: $camera.settings.videoResolution) {
                ForEach(VideoResolution.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            Picker("Frame rate", selection: $camera.settings.frameRate) {
                ForEach(camera.isAvailable ? camera.frameRateOptions : CameraSettings.frameRates, id: \.self) { Text("\($0) fps").tag($0) }
            }
            .pickerStyle(.menu)
            Picker("Color", selection: $camera.settings.videoColor) {
                ForEach(VideoColor.allCases.filter { c in
                    !camera.isAvailable || c == .sdr || (c == .hdr && camera.supportsHDRVideo) || (c == .log && camera.supportsLog)
                }) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            Picker("Codec", selection: $camera.settings.codec) {
                ForEach(VideoCodec.allCases.filter { !camera.isAvailable || $0 != .proRes || camera.supportsProRes }) {
                    Text($0.title).tag($0)
                }
            }
            .pickerStyle(.menu)
            Picker("Stabilization", selection: $camera.settings.stabilization) {
                ForEach(Stabilization.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
        } label: {
            if !camera.activeVideoLabel.isEmpty {
                FormatChip(title: camera.activeVideoLabel, detail: "", symbol: nil)
            } else {
                FormatChip(title: s.videoResolution.title, detail: "\(s.frameRate) · \(s.videoColor.title)", symbol: nil)
            }
        }
        .accessibilityIdentifier("videoMenu")
    }
}

struct RecordingClock: View {
    let start: Date

    var body: some View {
        TimelineView(.periodic(from: start, by: 0.5)) { context in
            HStack(spacing: 8) {
                Circle().fill(.red).frame(width: 9, height: 9)
                    .opacity(Int(context.date.timeIntervalSince(start) * 2) % 2 == 0 ? 1 : 0.35)
                Text(DurationFormat.clock(context.date.timeIntervalSince(start)))
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(Capsule().fill(Color.red.opacity(0.25)))
        }
        .accessibilityIdentifier("recordingClock")
    }
}

// MARK: Shutter buttons

struct ShutterButton: View {
    var isBusy: Bool
    var isCounting = false
    var action: () -> Void
    @State private var pressed = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(.white, lineWidth: 4).frame(width: 80, height: 80)
                Circle().fill(isCounting ? Theme.accent : .white).frame(width: 66, height: 66).scaleEffect(pressed ? 0.86 : 1)
                if isCounting {
                    Image(systemName: "xmark").font(.system(size: 22, weight: .heavy)).foregroundStyle(.black)
                }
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
        .accessibilityLabel(isCounting ? "Cancel timer" : "Take photo")
    }
}

struct RecordButton: View {
    var isRecording: Bool
    var action: () -> Void
    @State private var pressed = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(.white, lineWidth: 4).frame(width: 80, height: 80)
                RoundedRectangle(cornerRadius: isRecording ? 8 : 33, style: .continuous)
                    .fill(Color.red)
                    .frame(width: isRecording ? 32 : 66, height: isRecording ? 32 : 66)
                    .scaleEffect(pressed ? 0.88 : 1)
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isRecording)
        }
        .buttonStyle(PressStyle(pressed: $pressed))
        .accessibilityLabel(isRecording ? "Stop recording" : "Record video")
    }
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

// MARK: Mode switch

enum ModeTab: String, CaseIterable {
    case photo, video, scan
    var title: String {
        switch self {
        case .photo: "Photo"
        case .video: "Video"
        case .scan: "3D Scan"
        }
    }
    var cameraMode: CameraMode? {
        switch self {
        case .photo: .photo
        case .video: .video
        case .scan: nil
        }
    }
}

struct ModeSwitch: View {
    var selected: ModeTab
    var onSelect: (ModeTab) -> Void
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 2) {
            ForEach(ModeTab.allCases, id: \.self) { tab in
                Button {
                    guard tab != selected else { return }
                    UISelectionFeedbackGenerator().selectionChanged()
                    onSelect(tab)
                } label: {
                    Text(tab.title)
                        .font(.system(size: 14, weight: tab == selected ? .semibold : .medium, design: .rounded))
                        .foregroundStyle(tab == selected ? Theme.accent : .white.opacity(0.7))
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background {
                            if tab == selected {
                                Capsule().fill(.white.opacity(0.14)).matchedGeometryEffect(id: "pill", in: pill)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("mode\(tab.rawValue.capitalized)")
            }
        }
        .padding(3)
        .background(Capsule().fill(.white.opacity(0.06)))
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: selected)
    }
}

// MARK: Viewfinder pieces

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

/// The focus square, with a sun beside it that rides up and down with exposure.
struct FocusReticle: View {
    var bias: Float
    var range: ClosedRange<Float>
    var locked: Bool
    var showSun: Bool
    @State private var settled = false

    private let size: CGFloat = 76
    private let track: CGFloat = 120

    var body: some View {
        let span = max(range.upperBound - range.lowerBound, 0.01)
        let t = CGFloat((bias - range.lowerBound) / span)
        let sunY = track / 2 - t * track
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Theme.accent, lineWidth: locked ? 2.2 : 1.5)
                .frame(width: size, height: size)
                .overlay {
                    // Tick marks on each side, like a lens reticle.
                    ForEach(0..<4) { i in
                        Rectangle().fill(Theme.accent).frame(width: 1.5, height: 7)
                            .offset(y: -size / 2 + 3.5)
                            .rotationEffect(.degrees(Double(i) * 90))
                    }
                }
                .scaleEffect(settled ? 1 : 1.4)
                .opacity(settled ? 1 : 0.3)
            if showSun {
                ZStack {
                    Capsule().fill(Theme.accent.opacity(0.55)).frame(width: 1.5, height: track)
                    Image(systemName: "sun.max.fill")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(Theme.accent)
                        .shadow(color: .black.opacity(0.4), radius: 3)
                        .background(Circle().fill(Color.black.opacity(0.001)).frame(width: 26, height: 26))
                        .offset(y: sunY)
                    if abs(bias) >= 0.05 {
                        Text(ExposureFormat.bias(bias))
                            .font(.system(size: 11, weight: .heavy, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Theme.accent)
                            .fixedSize()
                            .offset(x: 26, y: sunY)
                    }
                }
                .offset(x: size / 2 + 18)
                .transition(.opacity)
            }
        }
        .frame(width: size + 120, height: track + 30)
        .onAppear { withAnimation(.spring(response: 0.3, dampingFraction: 0.62)) { settled = true } }
        .animation(.interactiveSpring(response: 0.18, dampingFraction: 0.86), value: bias)
        .animation(.easeOut(duration: 0.2), value: showSun)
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

/// Shows the scene Smart mode picked. Tap to turn Smart off for a plain natural develop.
struct SmartBadge: View {
    var scene: SmartScene
    var on: Bool
    var enhanced = true
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: on ? scene.symbol : "circle.slash")
                    .font(.system(size: 12, weight: .bold))
                    .contentTransition(.symbolEffect(.replace))
                Text(on ? scene.title.uppercased() : "SMART OFF")
                    .font(Theme.caps(11))
                    .tracking(1)
                    .contentTransition(.interpolate)
            }
            .foregroundStyle(on && scene != .general ? Theme.accent : .white)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(Capsule().fill(.black.opacity(0.4)))
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: scene)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("smartBadge")
        .accessibilityLabel(on ? "Smart scene: \(scene.title)" : "Smart scenes off")
    }
}

/// Shown while a night shot takes its frames.
struct NightHoldView: View {
    var progress: Double

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle().stroke(Color.white.opacity(0.2), lineWidth: 4)
                Circle()
                    .trim(from: 0, to: max(0.04, progress))
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.25), value: progress)
                Image(systemName: "moon.stars.fill")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(Theme.accent)
            }
            .frame(width: 70, height: 70)
            Text("HOLD STILL")
                .font(Theme.caps(12))
                .tracking(1.4)
                .foregroundStyle(.white)
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.black.opacity(0.45)))
        .accessibilityIdentifier("nightHold")
    }
}

/// Smart look controls: on or off, Natural or Enhanced, and strength.
struct LookPanel: View {
    @ObservedObject var camera: CameraController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(isOn: $camera.settings.smart) {
                Label("Smart scenes", systemImage: "sparkles").font(.system(size: 15, weight: .semibold, design: .rounded))
            }
            .accessibilityIdentifier("lookSmart")
            Picker("Style", selection: $camera.settings.enhanced) {
                Text("Natural").tag(false)
                Text("Enhanced").tag(true)
            }
            .pickerStyle(.segmented)
            .disabled(!camera.settings.smart)
            .accessibilityIdentifier("lookStyle")
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    CapsLabel("Strength")
                    Spacer()
                    Text("\(Int((camera.settings.strength * 100).rounded()))%")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Theme.accent)
                }
                Slider(value: $camera.settings.strength, in: 0...1)
                    .accessibilityIdentifier("lookStrength")
            }
            .disabled(!camera.settings.smart)
            Toggle("Show look live", isOn: $camera.settings.liveLook)
                .font(.system(size: 14, weight: .medium, design: .rounded))
                .disabled(!camera.settings.smart)
        }
        .tint(Theme.accent)
        .padding(18)
        .frame(width: 290)
    }
}
