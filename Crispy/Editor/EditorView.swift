import ARKit
import QuickLook
import simd
import SwiftUI

struct EditorView: View {
    @StateObject private var model: EditorModel
    var onClose: () -> Void

    @State private var tool: EditorTool?
    @State private var group: EditorTool.Group = .shape
    @State private var showExport = false
    @State private var arURL: URL?
    @State private var renaming = false
    @State private var draftName = ""
    @State private var labelText = "CRISPY"
    @State private var labelHex = "#FFFFFF"
    @State private var labelSize: Float = 0.12
    @State private var sticker = "🔥"
    @State private var stickerSize: Float = 0.2
    @State private var toast: String?

    init(scan: Scan, store: ScanStore, onClose: @escaping () -> Void) {
        _model = StateObject(wrappedValue: EditorModel(scan: scan, store: store))
        self.onClose = onClose
    }

    var body: some View {
        ZStack {
            RadialGradient(colors: [Color(white: 0.17), Color(white: 0.04)], center: .init(x: 0.5, y: 0.42),
                           startRadius: 20, endRadius: 520)
                .ignoresSafeArea()
            if let display = model.display {
                ModelViewport(model: display, revision: model.displayRevision, showNose: tool == .transform,
                              mode: viewportMode,
                              overlay: tool == .select || tool == .clean || tool == .add ? model.selectionOverlay : nil,
                              overlayRevision: model.selectionRevision,
                              gizmoCenter: selectionHandles ? model.selectionCenter : nil,
                              gizmoMoves: selectionHandles, actions: viewportActions)
                    .ignoresSafeArea()
            } else if let error = model.loadError {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 32))
                    Text(error).multilineTextAlignment(.center)
                }
                .foregroundStyle(.white.opacity(0.8)).padding(40)
            } else {
                ProgressView().tint(.white).controlSize(.large)
            }
            VStack(spacing: 10) {
                topBar
                dimensionsPill
                if let hint = placementHint {
                    Text(hint)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .glassCapsule(interactive: false)
                        .transition(.opacity)
                }
                Spacer()
                if let tool {
                    EditorPanel(tool: tool, model: model, labelText: $labelText, labelHex: $labelHex,
                                labelSize: $labelSize, sticker: $sticker, stickerSize: $stickerSize)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .id(tool)
                }
                dock
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 6)
        }
        .overlay(alignment: .top) {
            if let toast {
                ToastView(text: toast).padding(.top, 70)
                    .task(id: toast) {
                        try? await Task.sleep(for: .seconds(2))
                        withAnimation { self.toast = nil }
                    }
            }
        }
        .preferredColorScheme(.dark)
        .animation(.spring(response: 0.36, dampingFraction: 0.86), value: tool)
        .onAppear { model.load() }
        .onChange(of: tool) { _, new in
            if new == .sculpt || new == .select || new == .add { model.prepareEngine() }
        }
        .onChange(of: model.notice) { _, new in
            guard let new else { return }
            toast = new
            model.notice = nil
        }
        .sheet(isPresented: $showExport) { ExportSheet(model: model) }
        .fullScreenCover(item: Binding(get: { arURL.map(IdentifiedURL.init) }, set: { arURL = $0?.url })) { item in
            ARPreview(url: item.url).ignoresSafeArea()
        }
        .alert("Rename", isPresented: $renaming) {
            TextField("Name", text: $draftName)
            Button("Save") { model.rename(draftName) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var placementHandler: ((SIMD3<Float>, SIMD3<Float>) -> Void)? {
        switch tool {
        case .text:
            guard !labelText.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return { point, normal in
                model.placeLabel(kind: .text, text: labelText, hex: labelHex, size: labelSize / max(model.edits.scale, 1e-4),
                                 at: point, normal: normal)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        case .sticker:
            return { point, normal in
                model.placeLabel(kind: .sticker, text: sticker, hex: "#FFFFFF", size: stickerSize / max(model.edits.scale, 1e-4),
                                 at: point, normal: normal)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        default:
            return nil
        }
    }

    private var placementHint: String? {
        switch tool {
        case .text: "Tap the model to place your text"
        case .sticker: "Tap the model to stick it on"
        case .select: model.selection.isEmpty ? "Paint over the parts you want" : (selectionHandles ? "Drag arrows to move, rings to turn, cubes to size" : nil)
        default: nil
        }
    }

    /// The selection shows move handles instead of the selection brush.
    private var selectionHandles: Bool {
        (tool == .select || tool == .add) && model.moveSelection && !model.selection.isEmpty
    }

    private var viewportMode: ViewportMode {
        if selectionHandles { return .gizmo }
        return switch tool {
        case .sculpt: .brush(radius: CGFloat(model.brushSize))
        case .select: .brush(radius: CGFloat(model.selectSize))
        case .transform: .gizmo
        default: .orbit
        }
    }

    private var viewportActions: ViewportActions {
        var actions = ViewportActions()
        actions.onTap = placementHandler
        let model = self.model
        if selectionHandles {
            actions.onGizmoBegin = { model.beginSelectionTransform() }
            actions.onTranslate = { axis, distance in model.translateSelection(axis: axis, by: distance) }
            actions.onRotate = { axis, radians in model.rotateSelection(axis: axis, radians: radians) }
            actions.onStretch = { axis, factor in model.scaleSelection(axis: axis, by: factor) }
            actions.onGizmoEnd = { model.endSelectionTransform() }
            return actions
        }
        switch tool {
        case .sculpt:
            actions.onBrush = { point, radius, began in
                if began { model.beginStroke(at: point, radius: radius) } else { model.stroke(at: point, radius: radius) }
            }
            actions.onBrushDrag = { delta in model.grab(by: delta) }
            actions.onBrushEnd = { model.endStroke() }
        case .select:
            actions.onBrush = { point, radius, began in model.selectStroke(at: point, radius: radius, began: began) }
        case .transform:
            actions.onRotate = { axis, radians in model.rotate(axis: axis, radians: radians) }
            actions.onStretch = { axis, factor in model.stretch(axis: axis, by: factor) }
        default:
            break
        }
        return actions
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                model.finishEditing()
                onClose()
            } label: {
                Image(systemName: "chevron.left").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 44, height: 44).glassCircle()
            }
            .accessibilityLabel("Back")
            .accessibilityIdentifier("editorBack")

            Button {
                draftName = model.scan.name
                renaming = true
            } label: {
                Text(model.scan.name)
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 16).frame(height: 44)
                    .glassCapsule()
            }
            Spacer(minLength: 0)
            if model.isWorking { ProgressView().tint(.white) }
            Button { model.undo() } label: {
                Image(systemName: "arrow.uturn.backward").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 44, height: 44).glassCircle()
            }
            .disabled(!model.canUndo)
            .opacity(model.canUndo ? 1 : 0.4)
            .accessibilityLabel("Undo")
            .accessibilityIdentifier("undo")
            Button { model.redo() } label: {
                Image(systemName: "arrow.uturn.forward").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 44, height: 44).glassCircle()
            }
            .disabled(!model.canRedo)
            .opacity(model.canRedo ? 1 : 0.4)
            .accessibilityLabel("Redo")
            .accessibilityIdentifier("redo")
            Button {
                Task {
                    do { arURL = try await model.export(.usdz) } catch { toast = "Couldn't open AR" }
                }
            } label: {
                Image(systemName: "arkit").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 44, height: 44).glassCircle()
            }
            .accessibilityLabel("View in AR")
            .accessibilityIdentifier("arButton")
            Button { showExport = true } label: {
                Image(systemName: "square.and.arrow.up").font(.system(size: 17, weight: .semibold)).foregroundStyle(.black)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Theme.accent))
            }
            .accessibilityLabel("Share")
            .accessibilityIdentifier("shareButton")
        }
    }

    private var dimensionsPill: some View {
        let d = model.dimensions
        return HStack(spacing: 14) {
            dimension(d.z, "Long")
            dimension(d.x, "Wide")
            dimension(d.y, "Tall")
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .glassCapsule(interactive: false)
        .opacity(model.display == nil ? 0 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("dimensions")
    }

    private func dimension(_ meters: Float, _ caption: String) -> some View {
        VStack(spacing: 1) {
            Text(LengthFormat.string(meters)).font(.system(size: 14, weight: .heavy, design: .rounded)).monospacedDigit()
            Text(caption.uppercased()).font(Theme.caps(8)).tracking(1).foregroundStyle(.white.opacity(0.55))
        }
    }

    private var dock: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach(EditorTool.Group.allCases) { item in
                    let selected = group == item
                    Button {
                        guard group != item else { return }
                        group = item
                        if let current = tool, current.group != item { tool = nil }
                        UISelectionFeedbackGenerator().selectionChanged()
                    } label: {
                        Text(item.title)
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundStyle(selected ? .black : .white)
                            .padding(.horizontal, 16).frame(height: 30)
                            .background(Capsule().fill(selected ? Color.white : Color.white.opacity(0.1)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("group.\(item.rawValue)")
                }
            }
            toolRow
        }
        .disabled(model.display == nil)
    }

    private var toolRow: some View {
        HStack(spacing: 2) {
            ForEach(EditorTool.tools(in: group)) { item in
                let selected = tool == item
                Button {
                    tool = selected ? nil : item
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.symbol).font(.system(size: 17, weight: .semibold))
                        Text(item.title).font(.system(size: 10, weight: .semibold, design: .rounded))
                    }
                    .foregroundStyle(selected ? Theme.accent : .white)
                    .frame(maxWidth: .infinity).frame(height: 54)
                    .background(Capsule().fill(selected ? Color.white.opacity(0.12) : .clear))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tool.\(item.rawValue)")
            }
        }
        .padding(5)
        .glassCapsule()
    }
}

struct IdentifiedURL: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// AR Quick Look at real size, so a scanned car shows up life size in the driveway.
struct ARPreview: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { _ in
            context.coordinator.close()
        })
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(url: url, close: { dismiss() }) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        let url: URL
        let close: () -> Void
        init(url: URL, close: @escaping () -> Void) { self.url = url; self.close = close }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            let item = ARQuickLookPreviewItem(fileAt: url)
            item.allowsContentScaling = true
            return item
        }

        func previewControllerDidDismiss(_ controller: QLPreviewController) { close() }
    }
}
