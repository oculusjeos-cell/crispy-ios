import ARKit
import QuickLook
import simd
import SwiftUI

struct EditorView: View {
    @StateObject private var model: EditorModel
    var onClose: () -> Void

    @State private var tool: EditorTool?
    @State private var confirmDelete = false
    @State private var showExport = false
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
                ModelViewport(model: display, revision: model.displayRevision, showNose: turning,
                              mode: viewportMode,
                              overlay: tool == .fix || tool == .add ? model.selectionOverlay : nil,
                              overlayRevision: model.selectionRevision,
                              gizmoCenter: selectionHandles ? model.selectionCenter : nil,
                              gizmoMoves: selectionHandles,
                              gizmoSize: selectionHandles ? max(model.selectionExtent * 0.75, simd_reduce_max(model.dimensions) * 0.12) : nil,
                              actions: viewportActions)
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
                if let toast {
                    ToastView(text: toast)
                        .task(id: toast) {
                            try? await Task.sleep(for: .seconds(2.5))
                            withAnimation { self.toast = nil }
                        }
                } else if let hint = placementHint {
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
        .preferredColorScheme(.dark)
        .animation(.spring(response: 0.36, dampingFraction: 0.86), value: tool)
        .animation(.easeInOut(duration: 0.2), value: toast)
        .onAppear { model.load() }
        .onChange(of: tool) { _, new in
            if new == .sculpt || new == .fix || new == .add { model.prepareEngine() }
        }
        .onChange(of: model.notice) { _, new in
            guard let new else { return }
            toast = new
            model.notice = nil
        }
        .sheet(isPresented: $showExport) { ExportSheet(model: model) }
        .confirmationDialog("Delete this model?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                model.deleteScan()
                onClose()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The model and its photos are removed from this iPhone.")
        }
        .alert("Rename", isPresented: $renaming) {
            TextField("Name", text: $draftName)
            Button("Save") { model.rename(draftName) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var placementHandler: ((SIMD3<Float>, SIMD3<Float>) -> Void)? {
        guard tool == .decals else { return nil }
        if model.decalKind == .text {
            guard !labelText.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return { point, normal in
                model.placeLabel(kind: .text, text: labelText, hex: labelHex, size: labelSize / max(model.edits.scale, 1e-4),
                                 at: point, normal: normal)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        }
        return { point, normal in
            model.placeLabel(kind: .sticker, text: sticker, hex: "#FFFFFF", size: stickerSize / max(model.edits.scale, 1e-4),
                             at: point, normal: normal)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private var turning: Bool { tool == .size && model.sizeMode == .turn }

    private var picking: Bool { tool == .fix && model.fixMode == .pick }

    private var placementHint: String? {
        switch tool {
        case .decals: model.decalKind == .text ? "Tap the model to place your text" : "Tap the model to stick it on"
        case .fix where picking && model.selection.isEmpty: "Paint over the parts you want"
        case .fix where selectionHandles, .add where selectionHandles: "Arrows move, rings turn, cubes resize"
        case .sculpt: "Drag on the model to sculpt"
        default: nil
        }
    }

    /// The selection shows move handles instead of the selection brush.
    private var selectionHandles: Bool {
        (picking || tool == .add) && model.moveSelection && !model.selection.isEmpty
    }

    private var viewportMode: ViewportMode {
        if selectionHandles { return .gizmo }
        if turning { return .gizmo }
        switch tool {
        case .sculpt: return .brush(radius: CGFloat(model.brushSize))
        case .fix where picking: return .brush(radius: CGFloat(model.selectSize))
        default: return .orbit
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
        if turning {
            actions.onRotate = { axis, radians in model.rotate(axis: axis, radians: radians) }
            actions.onStretch = { axis, factor in model.stretch(axis: axis, by: factor) }
            return actions
        }
        switch tool {
        case .sculpt:
            actions.onBrush = { point, radius, began in
                if began { model.beginStroke(at: point, radius: radius) } else { model.stroke(at: point, radius: radius) }
            }
            actions.onBrushDrag = { delta in model.grab(by: delta) }
            actions.onBrushEnd = { model.endStroke() }
        case .fix where picking:
            actions.onBrush = { point, radius, began in model.selectStroke(at: point, radius: radius, began: began) }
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

            Spacer(minLength: 0)
            if model.isWorking { ProgressView().tint(.white).frame(width: 24) }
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
            Menu {
                Button { openAR() } label: { Label("View in AR", systemImage: "arkit") }
                Button { draftName = model.scan.name; renaming = true } label: { Label("Rename", systemImage: "pencil") }
                if !model.scan.isSample {
                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete model", systemImage: "trash") }
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 44, height: 44).glassCircle()
            }
            .accessibilityLabel("More")
            .accessibilityIdentifier("editorMenu")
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
        return VStack(spacing: 4) {
            Button {
                draftName = model.scan.name
                renaming = true
            } label: {
                Text(model.scan.name)
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("scanName")
            HStack(spacing: 14) {
                dimension(d.z, "Long")
                dimension(d.x, "Wide")
                dimension(d.y, "Tall")
            }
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
        HStack(spacing: 0) {
            ForEach(EditorTool.allCases) { item in
                let selected = tool == item
                Button {
                    tool = selected ? nil : item
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.symbol).font(.system(size: 17, weight: .semibold))
                        Text(item.title).font(.system(size: 10, weight: .semibold, design: .rounded))
                            .lineLimit(1).minimumScaleFactor(0.8)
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
        .disabled(model.display == nil)
    }

    private func openAR() {
        Task {
            do {
                let url = try await model.export(.usdz)
                ARQuickLook.present(url)
            } catch {
                toast = "Couldn't open AR"
            }
        }
    }
}

struct IdentifiedURL: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// AR Quick Look at real size, so a scanned car shows up life size in the driveway. Presented by UIKit itself
/// so its own close button works.
@MainActor
enum ARQuickLook {
    private static var source: Source?

    static func present(_ url: URL) {
        guard let root = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        let controller = QLPreviewController()
        let source = Source(url: url)
        Self.source = source
        controller.dataSource = source
        controller.delegate = source
        controller.modalPresentationStyle = .fullScreen
        top.present(controller, animated: true)
    }

    final class Source: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            let item = ARQuickLookPreviewItem(fileAt: url)
            item.allowsContentScaling = true
            return item
        }

        func previewControllerDidDismiss(_ controller: QLPreviewController) {
            Task { @MainActor in ARQuickLook.source = nil }
        }
    }
}
