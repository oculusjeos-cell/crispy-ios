import SwiftUI

enum ExposureFormat {
    static func shutter(_ seconds: Double) -> String {
        if seconds >= 0.4 { return String(format: seconds < 1 ? "%.1fs" : "%.0fs", seconds) }
        return "1/\(Int((1 / seconds).rounded()))"
    }

    static func bias(_ value: Float) -> String {
        abs(value) < 0.05 ? "±0" : String(format: "%+.1f", value)
    }
}

struct ProControlsBar: View {
    @ObservedObject var camera: CameraController
    @Binding var selection: ProControl?

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 5) {
                chip(.iso, title: "ISO", value: "\(Int(camera.iso.rounded()))", manual: camera.manualExposure)
                chip(.shutter, title: "Shutter", value: ExposureFormat.shutter(camera.shutter), manual: camera.manualExposure)
                chip(.exposure, title: "EV", value: ExposureFormat.bias(camera.bias), manual: camera.bias != 0)
                chip(.focus, title: "Focus", value: camera.manualFocus ? "\(Int(camera.lensPosition * 100))" : "AF",
                     manual: camera.manualFocus)
                chip(.whiteBalance, title: "WB", value: camera.manualWhiteBalance ? "\(Int(camera.temperature / 100) * 100)K" : "AWB",
                     manual: camera.manualWhiteBalance)
                chip(.tint, title: "Tint", value: camera.manualWhiteBalance ? String(format: "%+.0f", camera.tint) : "A",
                     manual: camera.manualWhiteBalance && abs(camera.tint) >= 0.5)
            }
            .padding(.horizontal, 10)

            if let selection {
                dial(for: selection)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
    }

    private func chip(_ control: ProControl, title: String, value: String, manual: Bool) -> some View {
        let selected = selection == control
        return Button {
            selection = selected ? nil : control
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            VStack(spacing: 2) {
                Text(value)
                    .font(.system(size: 15, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(manual ? Theme.accent : .white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(title.uppercased())
                    .font(Theme.caps(9))
                    .tracking(1)
                    .foregroundStyle(.white.opacity(0.55))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(selected ? Color.white.opacity(0.14) : Color.white.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(selected ? Theme.accent.opacity(0.8) : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pro.\(control.rawValue)")
    }

    @ViewBuilder
    private func dial(for control: ProControl) -> some View {
        HStack(spacing: 8) {
            switch control {
            case .iso:
                RulerDial(value: log2(Double(camera.iso)),
                          range: log2(Double(camera.isoRange.lowerBound))...log2(Double(camera.isoRange.upperBound)),
                          ticks: 60) { camera.setISO(Float(pow(2, $0))) }
            case .shutter:
                RulerDial(value: log2(camera.shutter),
                          range: log2(camera.shutterRange.lowerBound)...log2(camera.shutterRange.upperBound),
                          ticks: 70) { camera.setShutter(pow(2, $0)) }
            case .exposure:
                RulerDial(value: Double(camera.bias),
                          range: Double(camera.biasRange.lowerBound)...Double(camera.biasRange.upperBound),
                          ticks: 60, snap: 1.0 / 3.0) { camera.setBias(Float($0)) }
            case .focus:
                RulerDial(value: Double(camera.lensPosition), range: 0...1, ticks: 50) { camera.setFocus(Float($0)) }
            case .whiteBalance:
                RulerDial(value: Double(camera.temperature), range: 2500...9000, ticks: 65, snap: 100) {
                    camera.setTemperature(Float($0))
                }
            case .tint:
                RulerDial(value: Double(camera.tint), range: -150...150, ticks: 60, snap: 1) {
                    camera.setTint(Float($0))
                }
            }
            Button {
                camera.resetToAuto(control)
            } label: {
                Text("AUTO")
                    .font(Theme.caps(11))
                    .tracking(1)
                    .foregroundStyle(.white)
                    .frame(width: 58, height: 40)
                    .glassCapsule()
            }
            .accessibilityIdentifier("pro.auto")
        }
        .padding(.horizontal, 12)
    }
}

/// A horizontal ruler. Drag it left or right to change the value.
struct RulerDial: View {
    var value: Double
    var range: ClosedRange<Double>
    var ticks: Int
    var snap: Double? = nil
    var onChange: (Double) -> Void

    @State private var dragStart: Double?
    @State private var shown: Double?

    private let spacing: CGFloat = 9

    var body: some View {
        let current = shown ?? value
        let span = max(range.upperBound - range.lowerBound, 1e-6)
        let perTick = span / Double(ticks)
        GeometryReader { geo in
            Canvas { context, size in
                let mid = size.width / 2
                let offsetTicks = (current - range.lowerBound) / perTick
                for i in 0...ticks {
                    let x = mid + (CGFloat(i) - CGFloat(offsetTicks)) * spacing
                    guard x > -2, x < size.width + 2 else { continue }
                    let major = i % 5 == 0
                    let h: CGFloat = major ? 16 : 9
                    let fade = 1 - min(abs(x - mid) / mid, 1) * 0.8
                    let rect = CGRect(x: x - 0.75, y: (size.height - h) / 2, width: 1.5, height: h)
                    context.fill(Path(roundedRect: rect, cornerRadius: 0.75), with: .color(.white.opacity((major ? 0.85 : 0.45) * fade)))
                }
                let marker = CGRect(x: mid - 1.25, y: size.height / 2 - 14, width: 2.5, height: 28)
                context.fill(Path(roundedRect: marker, cornerRadius: 1.25), with: .color(Theme.accent))
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let start = dragStart ?? current
                        if dragStart == nil { dragStart = start }
                        var next = start - Double(g.translation.width / spacing) * perTick
                        next = min(max(next, range.lowerBound), range.upperBound)
                        if let snap { next = (next / snap).rounded() * snap }
                        if shown.map({ abs($0 - next) >= perTick * 0.999 }) ?? true {
                            UISelectionFeedbackGenerator().selectionChanged()
                        }
                        shown = next
                        onChange(next)
                    }
                    .onEnded { _ in
                        dragStart = nil
                        Task {
                            try? await Task.sleep(for: .milliseconds(500))
                            shown = nil
                        }
                    }
            )
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(height: 44)
        .background(Capsule().fill(Color.white.opacity(0.05)))
        .clipShape(Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Dial")
        .accessibilityValue(String(format: "%.2f", current))
        .accessibilityAdjustableAction { direction in
            let delta = direction == .increment ? perTick : -perTick
            let next = min(max(current + delta, range.lowerBound), range.upperBound)
            onChange(next)
        }
        .accessibilityIdentifier("ruler")
    }
}

struct CameraSettingsView: View {
    @ObservedObject var camera: CameraController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Smart scenes", isOn: $camera.settings.smart)
                    Picker("Format", selection: $camera.settings.format) {
                        ForEach(PhotoFormat.allCases) { Text($0.title).tag($0) }
                    }
                    if camera.settings.format == .crispy {
                        Picker("Look", selection: $camera.look) {
                            ForEach(Look.allCases) { Text($0.title).tag($0) }
                        }
                        Toggle("Keep a RAW copy", isOn: $camera.settings.keepRAW)
                    }
                    Picker("Resolution", selection: $camera.settings.megapixels) {
                        Text(camera.settings.format == .crispy ? "Auto" : "Max").tag(0)
                        ForEach(camera.megapixelOptions.reversed(), id: \.self) { Text("\($0) MP").tag($0) }
                    }
                    if camera.settings.format.isProcessedByApple {
                        Picker("Processing", selection: $camera.settings.processing) {
                            ForEach(Processing.allCases) { Text($0.title).tag($0) }
                        }
                    }
                    Toggle("Zero shutter lag", isOn: $camera.settings.zeroShutterLag)
                } header: {
                    Text("Photo")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(camera.settings.format.detail)
                        if camera.settings.format == .crispy {
                            Text("Tuned for \(camera.profile.name): \(camera.tuning.summary).")
                                .accessibilityIdentifier("deviceTuning")
                        }
                        if let timing = camera.lastTiming { Text(timing.text) }
                    }
                }

                Section {
                    Picker("Resolution", selection: $camera.settings.videoResolution) {
                        ForEach(VideoResolution.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Frame rate", selection: $camera.settings.frameRate) {
                        ForEach(CameraSettings.frameRates, id: \.self) { Text("\($0) fps").tag($0) }
                    }
                    Picker("Color", selection: $camera.settings.videoColor) {
                        ForEach(VideoColor.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Codec", selection: $camera.settings.codec) {
                        ForEach(VideoCodec.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Stabilization", selection: $camera.settings.stabilization) {
                        ForEach(Stabilization.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("Record sound", isOn: $camera.settings.recordAudio)
                } header: {
                    Text("Video")
                } footer: {
                    Text("If the camera can't do a combination (like 4K at 240 fps), Crispy picks the closest one it can.")
                }

                Section("Viewfinder") {
                    Toggle("Grid", isOn: $camera.settings.grid)
                    Toggle("Level", isOn: $camera.settings.level)
                    Toggle("Histogram in Pro", isOn: $camera.settings.histogram)
                    Toggle("Focus peaking", isOn: $camera.settings.peaking)
                    Toggle("Highlight zebras", isOn: $camera.settings.zebras)
                    Toggle("Mirror front camera", isOn: $camera.settings.mirrorFront)
                }

                Section {
                    Button("Restore best quality settings") {
                        let keep = camera.settings
                        var best = CameraSettings.best
                        best.grid = keep.grid
                        best.level = keep.level
                        best.histogram = keep.histogram
                        camera.settings = best
                        camera.resetAll()
                        camera.toast = "Best quality settings restored"
                    }
                    .accessibilityIdentifier("restoreBest")
                } footer: {
                    Text("Tap to focus. Press and hold to lock focus and exposure. Drag up or down to brighten or darken. Pinch to zoom.")
                }
            }
            .navigationTitle("Camera")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .tint(Theme.accent)
    }
}
