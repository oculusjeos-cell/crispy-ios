import SwiftUI
import UIKit

struct EditorPanel: View {
    let tool: EditorTool
    @ObservedObject var model: EditorModel
    @Binding var labelText: String
    @Binding var labelHex: String
    @Binding var labelSize: Float
    @Binding var sticker: String
    @Binding var stickerSize: Float

    static let paints: [(String, String)] = [
        ("Snow", "#F2F2F0"), ("Graphite", "#2B2D31"), ("Midnight", "#0E1A3D"), ("Racing red", "#C8102E"),
        ("Electric blue", "#1E5BFF"), ("Lime", "#9BE22A"), ("Sunset", "#FF6A13"), ("Violet", "#6B3FD6"),
        ("Gold", "#C9A23A"), ("Teal", "#0E8F8A"),
    ]
    static let stickers = ["🔥", "⚡️", "🏁", "⭐️", "💀", "👑", "🐍", "🦅", "🌸", "❤️", "😎", "🚀"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch tool {
            case .paint:
                paint
                finish
            case .sculpt: sculpt
            case .fix:
                segmented(FixMode.allCases, selection: $model.fixMode, id: "fixMode") { $0.title }
                if model.fixMode == .quick { clean } else { select }
            case .cut: cut
            case .add: addPanel
            case .decals:
                segmented([LabelItem.Kind.text, .sticker], selection: $model.decalKind, id: "decalKind") {
                    $0 == .text ? "Text" : "Sticker"
                }
                if model.decalKind == .text { text } else { stickerPanel }
            case .size:
                segmented(SizeMode.allCases, selection: $model.sizeMode, id: "sizeMode") { $0.title }
                if model.sizeMode == .size { size } else { transform }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(26)
    }

    // MARK: Paint

    private var paint: some View {
        VStack(alignment: .leading, spacing: 14) {
            CapsLabel("Paint")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    swatch(nil, name: "Original")
                    ForEach(Self.paints, id: \.1) { item in swatch(item.1, name: item.0) }
                    ColorPicker("", selection: Binding(
                        get: { ColorHex.color(model.edits.paint?.hex ?? "#FFFFFF") },
                        set: { model.edits.paint = Paint(hex: ColorHex.hex(from: $0), detail: model.edits.paint?.detail ?? 0.75) }
                    ), supportsOpacity: false)
                    .labelsHidden()
                    .frame(width: 40, height: 40)
                }
                .padding(.vertical, 2)
            }
            if model.edits.paint != nil {
                labeledSlider("Keep detail", value: Binding(
                    get: { Double(model.edits.paint?.detail ?? 0.75) },
                    set: { model.edits.paint?.detail = Float($0) }), range: 0...1, display: "\(Int((model.edits.paint?.detail ?? 0) * 100))%")
            }
        }
    }

    private func swatch(_ hex: String?, name: String) -> some View {
        let selected = model.edits.paint?.hex == hex
        return Button {
            model.edits.paint = hex.map { Paint(hex: $0, detail: model.edits.paint?.detail ?? 0.75) }
        } label: {
            ZStack {
                if let hex {
                    Circle().fill(ColorHex.color(hex))
                } else {
                    Circle().fill(AngularGradient(colors: [.red, .orange, .yellow, .green, .blue, .purple, .red], center: .center))
                        .opacity(0.8)
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                }
            }
            .frame(width: 40, height: 40)
            .overlay(Circle().stroke(selected ? Theme.accent : Color.white.opacity(0.25), lineWidth: selected ? 3 : 1))
            .padding(2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityIdentifier("paint.\(name)")
    }

    // MARK: Finish

    private var finish: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Finish.allCases) { item in
                    let selected = model.edits.finish == item
                    Button { model.edits.finish = item } label: {
                        Text(item.title)
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .foregroundStyle(selected ? .black : .white)
                            .padding(.horizontal, 14).frame(height: 36)
                            .background(Capsule().fill(selected ? Theme.accent : Color.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("finish.\(item.rawValue)")
                }
            }
        }
    }

    // MARK: Size

    private var size: some View {
        let real = model.realDimensions
        let longest = max(real.x, real.y, real.z, 0.001)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                CapsLabel("Size")
                Spacer()
                Text(scaleLabel).font(.system(size: 15, weight: .heavy, design: .rounded)).monospacedDigit()
                    .foregroundStyle(Theme.accent)
            }
            HStack(spacing: 8) {
                preset("Real", 1)
                preset("1:18", 1.0 / 18)
                preset("1:24", 1.0 / 24)
                preset("1:64", 1.0 / 64)
                preset("10 cm", 0.1 / longest)
            }
            labeledSlider("Scale", value: Binding(
                get: { Double(log10(model.edits.scale)) },
                set: { model.edits.scale = Float(pow(10, $0)) }), range: -2...log10(4.0), display: "")
        }
    }

    private var scaleLabel: String {
        let s = model.edits.scale
        if abs(s - 1) < 0.001 { return "Real size" }
        if s < 1 { return "1:\(Int((1 / s).rounded()))" }
        return String(format: "%.1f×", s)
    }

    private func preset(_ title: String, _ scale: Float) -> some View {
        let selected = abs(model.edits.scale - scale) < scale * 0.01
        return Button { model.edits.scale = scale } label: {
            Text(title)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(selected ? .black : .white)
                .frame(maxWidth: .infinity).frame(height: 36)
                .background(Capsule().fill(selected ? Theme.accent : Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("size.\(title)")
    }

    // MARK: Cut

    private var cut: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                CapsLabel("Cut away")
                Spacer()
                if !model.edits.crop.isFull {
                    Button("Reset") { model.edits.crop = CropBox() }
                        .font(.system(size: 13, weight: .semibold, design: .rounded)).tint(Theme.accent)
                }
            }
            axisRange("Height", axis: 1)
            axisRange("Width", axis: 0)
            axisRange("Length", axis: 2)
            HStack(spacing: 8) {
                actionChip("Make it real", symbol: "scissors", id: "cut.apply") { model.applyCut() }
                    .disabled(model.edits.crop.isFull)
                    .opacity(model.edits.crop.isFull ? 0.45 : 1)
                actionChip("Flat bottom", symbol: "rectangle.bottomhalf.filled", id: "cut.flat") { model.flatBottom() }
                Spacer(minLength: 0)
            }
            hint("Make it real cuts for good and closes the cut with a flat face, ready to print.")
        }
    }

    private func axisRange(_ title: String, axis: Int) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(.white.opacity(0.75))
                .frame(width: 58, alignment: .leading)
            RangeSlider(lower: Binding(get: { Double(model.edits.crop.lower[axis]) },
                                       set: { model.edits.crop.lower[axis] = Float($0) }),
                        upper: Binding(get: { Double(model.edits.crop.upper[axis]) },
                                       set: { model.edits.crop.upper[axis] = Float($0) }))
                .accessibilityIdentifier("cut.\(title.lowercased())")
        }
    }

    // MARK: Text and stickers

    private var text: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                CapsLabel("Text")
                Spacer()
                labelsMenu(kind: .text)
            }
            TextField("Your text", text: $labelText)
                .font(.system(size: 17, weight: .bold, design: .rounded))
                .textInputAutocapitalization(.characters)
                .padding(.horizontal, 14).frame(height: 44)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.08)))
                .accessibilityIdentifier("labelText")
            HStack(spacing: 10) {
                ForEach(["#FFFFFF", "#111111", "#FF6A13", "#C8102E", "#1E5BFF", "#9BE22A", "#C9A23A"], id: \.self) { hex in
                    Button { labelHex = hex } label: {
                        Circle().fill(ColorHex.color(hex)).frame(width: 28, height: 28)
                            .overlay(Circle().stroke(labelHex == hex ? Theme.accent : Color.white.opacity(0.3),
                                                     lineWidth: labelHex == hex ? 3 : 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            labeledSlider("Size", value: Binding(get: { Double(labelSize) }, set: { labelSize = Float($0) }),
                          range: 0.01...0.5, display: LengthFormat.string(labelSize))
        }
    }

    private var stickerPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                CapsLabel("Stickers")
                Spacer()
                labelsMenu(kind: .sticker)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 6), spacing: 6) {
                ForEach(Self.stickers, id: \.self) { emoji in
                    Button { sticker = emoji } label: {
                        Text(emoji).font(.system(size: 28))
                            .frame(maxWidth: .infinity).frame(height: 46)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(sticker == emoji ? Theme.accentSoft : Color.white.opacity(0.05)))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(sticker == emoji ? Theme.accent : .clear, lineWidth: 1.5))
                    }
                    .buttonStyle(.plain)
                }
            }
            labeledSlider("Size", value: Binding(get: { Double(stickerSize) }, set: { stickerSize = Float($0) }),
                          range: 0.02...1, display: LengthFormat.string(stickerSize))
        }
    }

    private func labelsMenu(kind: LabelItem.Kind) -> some View {
        let count = model.edits.labels.filter { $0.kind == kind }.count
        return Group {
            if count > 0 {
                HStack(spacing: 8) {
                    Button {
                        if let index = model.edits.labels.lastIndex(where: { $0.kind == kind }) {
                            model.edits.labels.remove(at: index)
                        }
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                    }
                    Button(role: .destructive) {
                        model.edits.labels.removeAll { $0.kind == kind }
                    } label: {
                        Text("Clear \(count)").font(.system(size: 13, weight: .semibold, design: .rounded))
                    }
                }
                .tint(Theme.accent)
            }
        }
    }

    // MARK: Sculpt

    private var sculpt: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(SculptBrush.allCases) { item in
                        let selected = model.brush == item
                        Button { model.brush = item } label: {
                            VStack(spacing: 4) {
                                Image(systemName: item.symbol).font(.system(size: 17, weight: .semibold))
                                Text(item.title).font(.system(size: 11, weight: .semibold, design: .rounded))
                            }
                            .foregroundStyle(selected ? .black : .white)
                            .frame(width: 62, height: 52)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(selected ? Theme.accent : Color.white.opacity(0.08)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("brush.\(item.rawValue)")
                    }
                }
            }
            labeledSlider("Size", value: $model.brushSize, range: 12...220, display: "\(Int(model.brushSize))")
            labeledSlider("Strength", value: $model.brushStrength, range: 0.05...1, display: "\(Int(model.brushStrength * 100))%")
            HStack(spacing: 8) {
                toggleChip("Mirror", symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right", isOn: $model.mirrorX)
                    .accessibilityIdentifier("sculpt.mirror")
                if model.brush.canInvert {
                    toggleChip("Dig in", symbol: "minus.circle", isOn: $model.brushInvert)
                }
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: Select

    private var select: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Picker("Brush", selection: $model.selectMode) {
                    ForEach(SelectMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 130)
                Slider(value: $model.selectSize, in: 8...160).tint(Theme.accent)
                Menu {
                    Button("Select all") { model.selectAll() }
                    Button("Select none") { model.clearSelection() }
                    Button("Swap selected and not") { model.invertSelection() }
                    Button("Grow to whole piece") { model.selectConnected() }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 22)).foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                }
                .accessibilityIdentifier("select.menu")
            }
            Text(model.selection.isEmpty ? "Nothing picked yet" : "\(model.selection.count.formatted()) triangles picked")
                .font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(model.selection.isEmpty ? Theme.secondaryText : Theme.accent)
                .accessibilityIdentifier("selectionCount")
            HStack(spacing: 8) {
                actionButton("Delete", symbol: "trash", id: "select.delete", destructive: true) { model.deleteSelection() }
                actionButton("Keep only", symbol: "checkmark.circle", id: "select.keep") { model.keepSelection() }
                Button { model.moveSelection.toggle() } label: {
                    actionLabel("Move", symbol: "move.3d", destructive: false, on: model.moveSelection)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("select.move")
                actionButton("Copy", symbol: "plus.square.on.square", id: "select.copy") { model.duplicateSelection() }
            }
            .disabled(model.selection.isEmpty)
            .opacity(model.selection.isEmpty ? 0.45 : 1)
        }
    }

    // MARK: Add

    private var addPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(Primitive.allCases) { item in
                    actionButton(item.title, symbol: item.symbol, id: "add.\(item.rawValue)") { model.addPrimitive(item) }
                }
            }
            if !model.selection.isEmpty {
                HStack(spacing: 8) {
                    toggleChip("Move", symbol: "move.3d", isOn: $model.moveSelection)
                    actionChip("Copy", symbol: "plus.square.on.square", id: "add.copy") { model.duplicateSelection() }
                    actionChip("Delete", symbol: "trash", id: "add.delete") { model.deleteSelection() }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: Clean

    private var clean: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                actionButton("Floating bits", symbol: "sparkles", id: "clean.loose") { model.removeLooseBits() }
                actionButton("Fill holes", symbol: "circle.dashed.inset.filled", id: "clean.fill") { model.fillHoles() }
                actionButton("Smooth", symbol: "drop", id: "clean.smooth") { model.smoothAll() }
                Menu {
                    Button("Keep 75% of the detail") { model.simplify(keep: 0.75) }
                    Button("Keep half") { model.simplify(keep: 0.5) }
                    Button("Keep a quarter") { model.simplify(keep: 0.25) }
                    Button("Keep 10%") { model.simplify(keep: 0.1) }
                } label: {
                    actionLabel("Lighter", symbol: "arrow.down.circle", destructive: false)
                }
                .accessibilityIdentifier("clean.simplify")
                actionButton("More detail", symbol: "square.grid.3x3", id: "clean.detail") { model.subdivide() }
                Menu {
                    Button("Copy right side to left") { model.symmetrize(keepRight: true) }
                    Button("Copy left side to right") { model.symmetrize(keepRight: false) }
                    Button("Flip left and right") { model.flip() }
                } label: {
                    actionLabel("Mirror", symbol: "square.split.2x1", destructive: false)
                }
                .accessibilityIdentifier("clean.symmetry")
            }
            HStack {
                Text("\(model.triangleCount.formatted()) triangles").font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit().foregroundStyle(Theme.secondaryText)
                    .accessibilityIdentifier("triangleCount")
                Spacer()
                if model.hasGeometryEdits {
                    Button { model.resetGeometry() } label: {
                        Label("Undo all fixes", systemImage: "arrow.counterclockwise")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                    }
                    .tint(Theme.accent)
                }
            }
        }
    }

    // MARK: Transform

    private var transform: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                stepButton("rotate.left", -90)
                Slider(value: Binding(get: { Double(model.edits.yawDegrees) }, set: { model.edits.yawDegrees = Float($0.rounded()) }),
                       in: -180...180)
                    .tint(Theme.accent)
                    .accessibilityIdentifier("turn.yaw")
                stepButton("rotate.right", 90)
                Text("\(Int(model.edits.yawDegrees))°").font(.system(size: 13, weight: .heavy, design: .rounded))
                    .monospacedDigit().foregroundStyle(Theme.accent).frame(width: 40, alignment: .trailing)
            }
            HStack(spacing: 8) {
                smallButton("Tip over", id: "turn.pitch") { model.rotate(axis: 0, radians: .pi / 2) }
                smallButton("Roll", id: "turn.roll") { model.rotate(axis: 2, radians: .pi / 2) }
                smallButton("Stand up", id: "turn.level") { model.resetTilt() }
                smallButton("Reset", id: "turn.reset") { model.resetTransform() }
            }
            DisclosureGroup("Stretch") {
                VStack(spacing: 8) {
                    stretchSlider("Wide", axis: 0)
                    stretchSlider("Tall", axis: 1)
                    stretchSlider("Long", axis: 2)
                }
                .padding(.top, 6)
            }
            .font(.system(size: 13, weight: .semibold, design: .rounded))
            .tint(.white)
            .accessibilityIdentifier("turn.stretch")
            hint("Drag the rings to turn, the cubes to stretch. The arrow marks the front.")
        }
    }

    private func stretchSlider(_ title: String, axis: Int) -> some View {
        labeledSlider(title, value: Binding(
            get: { Double(log2(model.edits.stretch[axis])) },
            set: { value in
                var s = model.edits.stretch
                s[axis] = Float(pow(2, value))
                model.edits.stretch = s
            }), range: -2...2, display: "\(Int((model.edits.stretch[axis] * 100).rounded()))%")
    }

    // MARK: Shared controls

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, design: .rounded)).foregroundStyle(.white.opacity(0.6))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func toggleChip(_ title: String, symbol: String, isOn: Binding<Bool>) -> some View {
        Button { isOn.wrappedValue.toggle() } label: {
            Label(title, systemImage: symbol)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(isOn.wrappedValue ? .black : .white)
                .padding(.horizontal, 12).frame(height: 34)
                .background(Capsule().fill(isOn.wrappedValue ? Theme.accent : Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }

    private func actionChip(_ title: String, symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 12).frame(height: 34)
                .background(Capsule().fill(Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func smallButton(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity).frame(height: 34)
                .background(Capsule().fill(Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func actionLabel(_ title: String, symbol: String, destructive: Bool, on: Bool = false) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
            Text(title).font(.system(size: 11, weight: .semibold, design: .rounded)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(on ? .black : (destructive ? Color(red: 1, green: 0.4, blue: 0.4) : .white))
        .frame(maxWidth: .infinity).frame(height: 52)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(on ? Theme.accent : Color.white.opacity(0.08)))
    }

    private func segmented<T: Hashable & Identifiable>(_ items: [T], selection: Binding<T>, id: String,
                                                       title: @escaping (T) -> String) -> some View {
        Picker("", selection: selection) {
            ForEach(items) { Text(title($0)).tag($0) }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier(id)
    }

    private func actionButton(_ title: String, symbol: String, id: String, destructive: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) { actionLabel(title, symbol: symbol, destructive: destructive) }
            .buttonStyle(.plain)
            .accessibilityIdentifier(id)
    }

    private func stepButton(_ symbol: String, _ delta: Float) -> some View {
        Button {
            var next = model.edits.yawDegrees + delta
            if next > 180 { next -= 360 }
            if next < -180 { next += 360 }
            model.edits.yawDegrees = next
        } label: {
            Image(systemName: symbol).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 40, height: 40).background(Circle().fill(Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }

    private func labeledSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, display: String) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(.white.opacity(0.75))
                .frame(width: 84, alignment: .leading)
            Slider(value: value, in: range).tint(Theme.accent)
            if !display.isEmpty {
                Text(display).font(.system(size: 13, weight: .bold, design: .rounded)).monospacedDigit()
                    .frame(width: 58, alignment: .trailing)
            }
        }
    }
}

/// Two-thumb slider over 0...1.
struct RangeSlider: View {
    @Binding var lower: Double
    @Binding var upper: Double
    private let thumb: CGFloat = 26
    private let minGap = 0.05

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width - thumb
            let lo = CGFloat(lower) * width, hi = CGFloat(upper) * width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12)).frame(height: 5).padding(.horizontal, thumb / 2)
                Capsule().fill(Theme.accent).frame(width: max(hi - lo, 0), height: 5).offset(x: lo + thumb / 2)
                knob.offset(x: lo).gesture(DragGesture().onChanged { g in
                    lower = min(max(0, Double((g.location.x - thumb / 2) / width)), upper - minGap)
                })
                knob.offset(x: hi).gesture(DragGesture().onChanged { g in
                    upper = max(min(1, Double((g.location.x - thumb / 2) / width)), lower + minGap)
                })
            }
            .frame(height: geo.size.height)
        }
        .frame(height: 30)
    }

    private var knob: some View {
        Circle().fill(.white).frame(width: thumb, height: thumb).shadow(color: .black.opacity(0.3), radius: 3, y: 1)
    }
}

struct ExportSheet: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var working: ExportFormat?
    @State private var ready: [ExportFormat: URL] = [:]
    @State private var share: IdentifiedURL?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                ForEach(ExportFormat.allCases) { format in
                    Button { export(format) } label: {
                        HStack(spacing: 14) {
                            Image(systemName: format.symbol).font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(Theme.accent).frame(width: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(format.title).font(.system(size: 17, weight: .bold, design: .rounded))
                                Text(format.detail).font(.system(size: 13, design: .rounded)).foregroundStyle(Theme.secondaryText)
                            }
                            Spacer()
                            if working == format {
                                ProgressView()
                            } else if let url = ready[format] {
                                Text(Self.size(of: url)).font(.system(size: 13, weight: .semibold, design: .rounded))
                                    .foregroundStyle(Theme.secondaryText)
                            } else {
                                Image(systemName: "chevron.right").foregroundStyle(Theme.secondaryText)
                            }
                        }
                        .padding(.horizontal, 16).frame(height: 70)
                        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color.white.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                    .disabled(working != nil)
                    .accessibilityIdentifier(ready[format] == nil ? "export.\(format.rawValue)" : "export.ready.\(format.rawValue)")
                }
                if let error {
                    Text(error).font(.system(size: 14, design: .rounded)).foregroundStyle(.red)
                }
                Spacer()
            }
            .padding(16)
            .navigationTitle("Share model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .tint(Theme.accent)
        .sheet(item: $share) { item in ShareSheet(items: [item.url]).ignoresSafeArea() }
    }

    private func export(_ format: ExportFormat) {
        working = format
        error = nil
        Task {
            do {
                let url = try await model.export(format)
                ready[format] = url
                working = nil
                if !ProcessInfo.processInfo.arguments.contains("-uiTesting") { share = IdentifiedURL(url: url) }
            } catch {
                self.error = "Couldn't make that file."
                working = nil
            }
        }
    }

    static func size(of url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
