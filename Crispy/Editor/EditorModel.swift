import Metal
import simd
import SceneKit
import SwiftUI
import UIKit

/// The editor's tools, one row at the bottom of the screen.
enum EditorTool: String, CaseIterable, Identifiable {
    case paint, sculpt, fix, cut, add, decals, size

    var id: String { rawValue }

    var title: String {
        switch self {
        case .paint: "Paint"
        case .sculpt: "Sculpt"
        case .fix: "Fix"
        case .cut: "Cut"
        case .add: "Add"
        case .decals: "Decals"
        case .size: "Size"
        }
    }

    var symbol: String {
        switch self {
        case .paint: "paintbrush.pointed"
        case .sculpt: "hand.point.up.braille"
        case .fix: "wand.and.sparkles"
        case .cut: "scissors"
        case .add: "plus.square.on.square"
        case .decals: "textformat"
        case .size: "ruler"
        }
    }
}

enum FixMode: String, CaseIterable, Identifiable {
    case quick, pick
    var id: String { rawValue }
    var title: String { self == .quick ? "Quick fixes" : "Pick parts" }
}

enum SizeMode: String, CaseIterable, Identifiable {
    case size, turn
    var id: String { rawValue }
    var title: String { self == .size ? "Size" : "Turn" }
}

/// How the selection brush changes the selection.
enum SelectMode: String, CaseIterable, Identifiable {
    case add, remove
    var id: String { rawValue }
    var title: String { self == .add ? "Add" : "Erase" }
}

@MainActor
final class EditorModel: ObservableObject {
    @Published private(set) var scan: Scan
    @Published var edits: ScanEdits {
        didSet {
            guard edits != oldValue else { return }
            if !restoring { recordEditsChange(from: oldValue) }
            requestRebuild()
            scheduleSave()
        }
    }
    @Published private(set) var display: CrispyModel?
    /// Bumped every time `display` changes, so the viewport knows to redraw.
    @Published private(set) var displayRevision = 0
    @Published private(set) var frame = EditFrame.identity
    @Published private(set) var loadError: String?
    @Published private(set) var isWorking = false
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published var notice: String?

    // Sculpt settings.
    @Published var brush: SculptBrush = .draw
    @Published var brushSize: Double = 60
    @Published var brushStrength: Double = 0.5
    @Published var brushInvert = false
    @Published var mirrorX = false

    // Selection, as triangle numbers across all parts of the geometry.
    @Published private(set) var selection = Set<Int>()
    @Published private(set) var selectionOverlay: MeshPart?
    @Published private(set) var selectionRevision = 0
    @Published var selectMode: SelectMode = .add
    @Published var selectSize: Double = 40
    /// Shows move handles on the selection.
    @Published var moveSelection = false
    @Published var fixMode: FixMode = .quick
    @Published var sizeMode: SizeMode = .size
    @Published var decalKind: LabelItem.Kind = .text
    /// Center of the selection in the shown frame, for its move handles.
    @Published private(set) var selectionCenter: SIMD3<Float>?
    /// Largest side of the selection in the shown frame.
    @Published private(set) var selectionExtent: Float = 0

    let store: ScanStore
    private var base: CrispyModel?
    private var original: CrispyModel?
    private var engine: SculptEngine?
    private var engineTask: Task<SculptEngine, Never>?
    private var strokeActive = false
    private var rebuildInFlight = false
    private var rebuildPending = false
    private var loading = false
    private var deleted = false
    private var opRunning = false
    private var saveTask: Task<Void, Never>?
    private var geometryNeedsSave = false
    private var styleCache: (key: String, parts: [(SurfaceMaterial, CGImage?)])?
    private var restoring = false
    private var undoStack: [HistoryEntry] = []
    private var redoStack: [HistoryEntry] = []
    private var editGroupOpen = false
    private var editGroupTask: Task<Void, Never>?
    private var highestRevision = 0
    private var triangleOffsets: [Int] = []
    /// Keeps the model from re-centering while a stroke or handle drag is under way.
    private var frozenOffset: SIMD3<Float>?
    private var transformActive = false
    private var transformFrame = EditFrame.identity
    private var transformPivot = SIMD3<Float>.zero
    private var transformMove = SIMD3<Float>.zero
    private var transformTurn = simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
    private var transformScale = SIMD3<Float>(1, 1, 1)

    private struct HistoryEntry {
        var edits: ScanEdits
        var geometry: CrispyModel?
        var selection: Set<Int>
    }

    init(scan: Scan, store: ScanStore) {
        self.scan = scan
        self.store = store
        self.edits = scan.edits
        highestRevision = scan.edits.geometryRevision
    }

    func load() {
        guard base == nil, !loading else { return }
        let isSample = scan.isSample, url = store.modelURL(for: scan)
        let editedURL = scan.edits.geometryRevision > 0 ? store.editedMeshURL(for: scan) : nil
        loading = true
        updateWorking()
        Task {
            do {
                let loaded = try await Task.detached(priority: .userInitiated) { () -> (CrispyModel, CrispyModel) in
                    let original = isSample ? SampleModels.coupe() : MeshOps.grounded(try MeshImporter.load(usdz: url))
                    let current = try ScanStore.loadBase(isSample: isSample, modelURL: url, editedURL: editedURL)
                    return (original, current)
                }.value
                original = loaded.0
                setBase(loaded.1)
                loading = false
                requestRebuild()
            } catch {
                loadError = error.localizedDescription
                loading = false
                updateWorking()
            }
        }
    }

    private func updateWorking() {
        isWorking = loading || opRunning || (display == nil && loadError == nil)
    }

    private func setBase(_ model: CrispyModel) {
        base = model
        engine = nil
        engineTask?.cancel()
        engineTask = nil
        var offsets: [Int] = []
        var total = 0
        for part in model.parts { offsets.append(total); total += part.triangleCount }
        triangleOffsets = offsets
    }

    var dimensions: SIMD3<Float> { display.map { CrispyModel(parts: $0.parts.filter { $0.name != "text" && $0.name != "sticker" }).bounds.size } ?? .zero }

    /// Real size of the unscaled scan, in meters.
    var realDimensions: SIMD3<Float> { dimensions / max(edits.scale, 1e-6) }

    var triangleCount: Int { base?.triangleCount ?? 0 }

    var hasGeometryEdits: Bool { edits.geometryRevision > 0 }

    // MARK: Rebuild

    /// Rebuilds the shown model. Requests made while one is running fold into one more run, so dragging stays live.
    private func requestRebuild() {
        guard let base else { return }
        if rebuildInFlight { rebuildPending = true; return }
        rebuildInFlight = true
        let edits = self.edits
        let styleKey = "\(edits.paint?.hex ?? "-")|\(edits.paint?.detail ?? 0)|\(edits.finish.rawValue)|\(base.parts.count)"
        let cached = styleCache?.key == styleKey ? styleCache?.parts : nil
        let liveMesh = strokeActive ? engine?.mesh : nil
        let fixedOffset = frozenOffset
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (EditFrame, [MeshPart], [(SurfaceMaterial, CGImage?)]) in
                var geometry = base
                if let liveMesh { liveMesh.write(to: &geometry, normals: liveMesh.normals()) }
                let shaped = EditPipeline.shaped(geometry, edits: edits, fixedOffset: fixedOffset)
                if let cached, cached.count == shaped.parts.count {
                    let parts = zip(shaped.parts, cached).map { pair -> MeshPart in
                        var p = pair.0
                        p.material = pair.1.0
                        p.texture = pair.1.1
                        return p
                    }
                    return (shaped.frame, parts, cached)
                }
                let styled = EditPipeline.styled(shaped.parts, edits: edits)
                return (shaped.frame, styled, styled.map { ($0.material, $0.texture) })
            }.value
            styleCache = (styleKey, result.2)
            frame = result.0
            display = CrispyModel(parts: result.1 + EditPipeline.labels(edits, frame: result.0))
            displayRevision += 1
            rebuildInFlight = false
            if !selection.isEmpty { refreshSelectionOverlay() }
            if rebuildPending {
                rebuildPending = false
                requestRebuild()
            }
            updateWorking()
        }
    }

    // MARK: Saving

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            saveNow(async: true)
        }
    }

    private func saveNow(async: Bool) {
        guard !deleted else { return }
        scan.edits = edits
        store.save(scan)
        guard geometryNeedsSave else { return }
        geometryNeedsSave = false
        let url = store.editedMeshURL(for: scan)
        let geometry = edits.geometryRevision > 0 ? base : nil
        if async {
            Task.detached(priority: .utility) { ScanStore.saveEdited(geometry, to: url) }
        } else {
            ScanStore.saveEdited(geometry, to: url)
        }
    }

    func rename(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        scan.name = trimmed
        store.save(scan)
    }

    /// Removes the scan for good. Nothing is saved after this.
    func deleteScan() {
        saveTask?.cancel()
        deleted = true
        store.delete(scan)
    }

    func finishEditing() {
        guard !deleted else { return }
        saveTask?.cancel()
        if strokeActive { endStroke() }
        saveNow(async: false)
        if let display { store.saveThumbnail(Self.snapshot(display), for: scan) }
    }

    // MARK: Undo

    private var historyLimit: Int {
        let bytes = max(1, (base?.vertexCount ?? 0) * 40)
        return min(40, max(8, 160_000_000 / bytes))
    }

    private func currentEntry() -> HistoryEntry { HistoryEntry(edits: edits, geometry: base, selection: selection) }

    private func push(_ entry: HistoryEntry) {
        undoStack.append(entry)
        if undoStack.count > historyLimit { undoStack.removeFirst(undoStack.count - historyLimit) }
        redoStack.removeAll()
        canUndo = true
        canRedo = false
    }

    /// Slider drags and taps that come quickly after each other undo as one step.
    private func recordEditsChange(from old: ScanEdits) {
        if !editGroupOpen {
            push(HistoryEntry(edits: old, geometry: base, selection: selection))
            editGroupOpen = true
        }
        editGroupTask?.cancel()
        editGroupTask = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            editGroupOpen = false
        }
    }

    private func closeEditGroup() {
        editGroupTask?.cancel()
        editGroupOpen = false
    }

    func undo() {
        guard !strokeActive, !opRunning, let entry = undoStack.popLast() else { return }
        closeEditGroup()
        redoStack.append(currentEntry())
        restore(entry)
    }

    func redo() {
        guard !strokeActive, !opRunning, let entry = redoStack.popLast() else { return }
        closeEditGroup()
        undoStack.append(currentEntry())
        restore(entry)
    }

    private func restore(_ entry: HistoryEntry) {
        let geometryChanged = entry.edits.geometryRevision != edits.geometryRevision
        restoring = true
        edits = entry.edits
        restoring = false
        if geometryChanged, let geometry = entry.geometry {
            setBase(geometry)
            geometryNeedsSave = true
            scheduleSave()
            requestRebuild()
        }
        setSelection(entry.selection)
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        UISelectionFeedbackGenerator().selectionChanged()
    }

    /// Replaces the geometry as one undo step.
    private func commitGeometry(_ model: CrispyModel, keepSelection: Bool = false) {
        closeEditGroup()
        push(currentEntry())
        setBase(model)
        highestRevision += 1
        restoring = true
        edits.geometryRevision = highestRevision
        restoring = false
        geometryNeedsSave = true
        scheduleSave()
        if !keepSelection { setSelection([]) }
        requestRebuild()
    }

    // MARK: Sculpt

    /// Builds the sculpt data ahead of the first stroke.
    func prepareEngine() {
        guard engine == nil, engineTask == nil, let base else { return }
        let task = Task.detached(priority: .userInitiated) { SculptEngine(model: base) }
        engineTask = task
        Task {
            let built = await task.value
            if engineTask == task, self.engine == nil { engine = built }
            if engineTask == task { engineTask = nil }
        }
    }

    private func readyEngine() -> SculptEngine? {
        if let engine { return engine }
        guard let base else { return nil }
        engineTask?.cancel()
        engineTask = nil
        let built = SculptEngine(model: base)
        engine = built
        return built
    }

    private func basePoints(for point: SIMD3<Float>) -> [SIMD3<Float>] {
        var points = [frame.invert(point)]
        if mirrorX { points.append(frame.invert(SIMD3(-point.x, point.y, point.z))) }
        return points
    }

    func beginStroke(at point: SIMD3<Float>, radius: Float) {
        guard !opRunning, let engine = readyEngine() else { return }
        closeEditGroup()
        push(currentEntry())
        strokeActive = true
        frozenOffset = frame.offset
        let baseRadius = radius / max(frame.meanScale, 1e-6)
        if brush == .grab {
            engine.beginGrab(centers: basePoints(for: point), radius: baseRadius)
        } else {
            stroke(at: point, radius: radius)
        }
    }

    func stroke(at point: SIMD3<Float>, radius: Float) {
        guard strokeActive, let engine, brush != .grab else { return }
        let baseRadius = radius / max(frame.meanScale, 1e-6)
        for center in basePoints(for: point) {
            engine.dab(center: center, radius: baseRadius, brush: brush, strength: Float(brushStrength),
                       invert: brushInvert && brush.canInvert)
        }
        requestRebuild()
    }

    /// Grab movement since the stroke began, in the shown model's frame.
    func grab(by delta: SIMD3<Float>) {
        guard strokeActive, let engine, brush == .grab else { return }
        var deltas = [frame.invertVector(delta)]
        if mirrorX { deltas.append(frame.invertVector(SIMD3(-delta.x, delta.y, delta.z))) }
        engine.moveGrab(deltas: deltas)
        requestRebuild()
    }

    func endStroke() {
        frozenOffset = nil
        guard strokeActive, let engine, var geometry = base else { strokeActive = false; return }
        engine.endGrab()
        strokeActive = false
        guard engine.hasTouched else {
            // Nothing moved: drop the undo step that the stroke opened.
            if !undoStack.isEmpty { undoStack.removeLast(); canUndo = !undoStack.isEmpty }
            requestRebuild()
            return
        }
        _ = engine.takeTouched()
        engine.refreshNormals()
        engine.mesh.write(to: &geometry, normals: engine.currentNormals())
        base = geometry
        highestRevision += 1
        restoring = true
        edits.geometryRevision = highestRevision
        restoring = false
        geometryNeedsSave = true
        scheduleSave()
        requestRebuild()
    }

    // MARK: Selection

    private func setSelection(_ new: Set<Int>) {
        guard new != selection else { return }
        selection = new
        refreshSelectionOverlay()
    }

    func selectStroke(at point: SIMD3<Float>, radius: Float, began: Bool) {
        guard let engine = readyEngine() else { return }
        if began { closeEditGroup(); push(currentEntry()) }
        let baseRadius = radius / max(frame.meanScale, 1e-6)
        var next = selection
        for center in basePoints(for: point) {
            let hits = engine.triangles(near: center, radius: baseRadius)
            if selectMode == .add { next.formUnion(hits) } else { next.subtract(hits) }
        }
        setSelection(next)
    }

    func selectAll() {
        guard let base else { return }
        closeEditGroup(); push(currentEntry())
        setSelection(Set(0..<base.triangleCount))
    }

    func clearSelection() {
        guard !selection.isEmpty else { return }
        closeEditGroup(); push(currentEntry())
        setSelection([])
    }

    func invertSelection() {
        guard let base else { return }
        closeEditGroup(); push(currentEntry())
        setSelection(Set(0..<base.triangleCount).subtracting(selection))
    }

    func selectConnected() {
        guard let base, !selection.isEmpty, !opRunning else { return }
        let seeds = selection
        opRunning = true
        updateWorking()
        Task {
            let connected = await Task.detached(priority: .userInitiated) { MeshTools.connected(base, to: seeds) }.value
            opRunning = false
            closeEditGroup()
            push(currentEntry())
            setSelection(connected)
            updateWorking()
        }
    }

    private func refreshSelectionOverlay() {
        selectionRevision += 1
        guard let base, !selection.isEmpty else { selectionOverlay = nil; selectionCenter = nil; return }
        var overlay = MeshPart(name: "selection", positions: [], indices: [])
        overlay.positions.reserveCapacity(selection.count * 3)
        let lift = 0.002 * max(frame.meanScale, 0.05)
        let live = strokeActive ? engine?.mesh : nil
        for t in selection {
            var lo = 0, hi = triangleOffsets.count - 1
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if triangleOffsets[mid] <= t { lo = mid } else { hi = mid - 1 }
            }
            let pi = lo
            guard pi < base.parts.count else { continue }
            let part = base.parts[pi]
            let local = t - triangleOffsets[pi]
            guard local >= 0, local * 3 + 2 < part.indices.count else { continue }
            func position(_ index: UInt32) -> SIMD3<Float> {
                if let live { return live.positions[Int(live.weldOf[live.partOffsets[pi] + Int(index)])] }
                return part.positions[Int(index)]
            }
            let a = frame.apply(position(part.indices[local * 3]))
            let b = frame.apply(position(part.indices[local * 3 + 1]))
            let c = frame.apply(position(part.indices[local * 3 + 2]))
            let n = simd_cross(b - a, c - a)
            let offset = simd_length(n) > 1e-12 ? simd_normalize(n) * lift : .zero
            let start = UInt32(overlay.positions.count)
            overlay.positions += [a + offset, b + offset, c + offset]
            overlay.indices += [start, start + 1, start + 2]
        }
        if transformActive {
            selectionCenter = transformPivot + transformMove
        } else {
            var b = Bounds.empty
            for p in overlay.positions { b.include(p) }
            selectionCenter = b.isEmpty ? nil : b.center
            selectionExtent = b.isEmpty ? 0 : simd_reduce_max(b.size)
        }
        overlay.material = SurfaceMaterial(baseColor: SIMD4(1, 0.25, 0.02, 0.55), metallic: 0, roughness: 1, doubleSided: true,
                                           usesAlpha: true)
        selectionOverlay = overlay
    }

    // MARK: Geometry operations

    private struct OpResult {
        var model: CrispyModel?
        var message: String?
        var selection: Set<Int>?
    }

    /// Runs a geometry change off the main thread. `work` returns the new geometry, or nil for no change.
    private func runOperation(_ title: String,
                              _ work: @escaping (CrispyModel, EditFrame) -> (CrispyModel?, String?),
                              after: (() -> Void)? = nil) {
        perform { base, frame in
            let result = work(base, frame)
            return OpResult(model: result.0, message: result.1, selection: nil)
        } after: { after?() }
    }

    private func perform(_ work: @escaping (CrispyModel, EditFrame) -> OpResult, after: (() -> Void)? = nil) {
        guard !opRunning, !strokeActive, let base else { return }
        opRunning = true
        updateWorking()
        let frame = self.frame
        Task {
            let result = await Task.detached(priority: .userInitiated) { work(base, frame) }.value
            opRunning = false
            if let model = result.model {
                commitGeometry(model)
                if let picked = result.selection { setSelection(picked) }
                after?()
            }
            if let message = result.message { notice = message }
            updateWorking()
        }
    }

    // MARK: Shapes, copies and cuts

    /// Adds a shape beside the model, selected so its handles can move it straight away.
    func addPrimitive(_ primitive: Primitive) {
        let size = max(simd_reduce_max(dimensions), 0.05) * 0.2
        perform { base, frame in
            let shown = CrispyModel(parts: base.parts.map { MeshOps.transformed($0, by: frame) }).bounds
            var part = primitive.part()
            let placeX: Float = shown.max.x + size * 0.7
            let placeY: Float = max(shown.min.y, 0)
            let place = SIMD3<Float>(placeX, placeY, shown.center.z)
            part.positions = part.positions.map { frame.invert($0 * size + place) }
            var model = base
            let first = model.triangleCount
            model.parts.append(part)
            MeshTools.refreshNormals(&model)
            return OpResult(model: model, message: "\(primitive.title) added. Drag the handles to place it.",
                            selection: Set(first..<model.triangleCount))
        }
        moveSelection = true
    }

    /// Copies the selection a little to the side and selects the copy.
    func duplicateSelection() {
        guard let center = selectionCenter, let overlay = selectionOverlay else { return }
        let picked = selection
        var b = Bounds.empty
        for p in overlay.positions { b.include(p) }
        let shift = SIMD3<Float>(max(b.size.x * 1.15, 0.02), 0, 0)
        _ = center
        perform { base, frame in
            let result = MeshTools.duplicate(base, picked) { frame.invert(frame.apply($0) + shift) }
            return OpResult(model: result.model, message: "Copied", selection: result.copy)
        }
        moveSelection = true
    }

    /// Makes the Cut box permanent with clean, closed edges.
    func applyCut() {
        let edits = self.edits
        guard !edits.crop.isFull else { return }
        perform { base, _ in
            let rotation = edits.rotation
            var rb = Bounds.empty
            for part in base.parts { for p in part.positions { rb.include(rotation.act(p)) } }
            guard !rb.isEmpty else { return OpResult() }
            var model = base
            for axis in 0..<3 {
                for (fraction, sign) in [(edits.crop.lower[axis], Float(1)), (edits.crop.upper[axis], Float(-1))] {
                    if sign > 0 && fraction <= 0.0001 { continue }
                    if sign < 0 && fraction >= 0.9999 { continue }
                    var q = rb.center
                    q[axis] = rb.min[axis] + fraction * rb.size[axis]
                    var n = SIMD3<Float>(0, 0, 0)
                    n[axis] = sign
                    model = MeshTools.slice(model, point: rotation.inverse.act(q), normal: rotation.inverse.act(n), cap: true)
                }
            }
            return OpResult(model: model, message: "Cut with closed edges", selection: nil)
        } after: { [weak self] in
            guard let self else { return }
            self.restoring = true
            self.edits.crop = CropBox()
            self.restoring = false
        }
    }

    /// Slices a thin layer off the bottom so the model stands flat, for printing.
    func flatBottom() {
        let rotation = edits.rotation
        perform { base, _ in
            var rb = Bounds.empty
            for part in base.parts { for p in part.positions { rb.include(rotation.act(p)) } }
            guard !rb.isEmpty else { return OpResult() }
            var q = rb.center
            q.y = rb.min.y + rb.size.y * 0.01
            let model = MeshTools.slice(base, point: rotation.inverse.act(q), normal: rotation.inverse.act(SIMD3(0, 1, 0)), cap: true)
            return OpResult(model: model, message: "Flat bottom added", selection: nil)
        }
    }

    // MARK: Moving the selection

    func beginSelectionTransform() {
        guard !selection.isEmpty, !opRunning, !strokeActive, let engine = readyEngine() else { return }
        closeEditGroup()
        push(currentEntry())
        let baseCenter = engine.beginTransform(triangles: selection)
        transformFrame = frame
        transformPivot = frame.apply(baseCenter)
        transformMove = .zero
        transformTurn = simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
        transformScale = SIMD3(1, 1, 1)
        frozenOffset = frame.offset
        transformActive = true
        strokeActive = true
    }

    func translateSelection(axis: Int, by distance: Float) {
        guard transformActive, distance.isFinite else { return }
        transformMove[axis] += distance
        applySelectionTransform()
    }

    func rotateSelection(axis: Int, radians: Float) {
        guard transformActive, radians.isFinite else { return }
        var unit = SIMD3<Float>(0, 0, 0)
        unit[axis] = 1
        transformTurn = simd_quatf(angle: radians, axis: unit) * transformTurn
        applySelectionTransform()
    }

    func scaleSelection(axis: Int, by factor: Float) {
        guard transformActive, factor.isFinite, factor > 0 else { return }
        transformScale[axis] = min(max(transformScale[axis] * factor, 0.02), 50)
        applySelectionTransform()
    }

    private func applySelectionTransform() {
        guard let engine else { return }
        let frame = transformFrame, pivot = transformPivot, move = transformMove, turn = transformTurn, scale = transformScale
        engine.applyTransform { p in
            frame.invert(pivot + move + scale * turn.act(frame.apply(p) - pivot))
        }
        selectionCenter = pivot + move
        requestRebuild()
    }

    func endSelectionTransform() {
        guard transformActive else { return }
        engine?.endTransform()
        transformActive = false
        endStroke()
    }

    func removeLooseBits() {
        runOperation("Cleaning") { base, _ in
            let result = MeshTools.removeLooseBits(base)
            guard result.removed > 0 else { return (nil, "No loose bits found") }
            return (result.model, "Removed \(result.removed.formatted()) loose triangles")
        }
    }

    func fillHoles() {
        runOperation("Filling") { base, _ in
            let result = MeshTools.fillHoles(base)
            guard result.filled > 0 else { return (nil, "No holes found") }
            return (result.model, result.filled == 1 ? "Filled 1 hole" : "Filled \(result.filled) holes")
        }
    }

    func smoothAll() {
        let only = selection.isEmpty ? nil : selection
        runOperation("Smoothing") { base, _ in
            (MeshTools.smooth(base, iterations: 2, only: only), nil)
        }
    }

    func simplify(keep ratio: Float) {
        runOperation("Simplifying") { base, _ in
            let out = MeshTools.simplify(base, ratio: ratio)
            return (out, "\(base.triangleCount.formatted()) → \(out.triangleCount.formatted()) triangles")
        }
    }

    func subdivide() {
        guard let base else { return }
        let only = selection.isEmpty ? nil : selection
        let added = (only?.count ?? base.triangleCount) * 3
        guard base.triangleCount + added <= 2_000_000 else {
            notice = "Too many triangles to add more detail. Simplify first."
            return
        }
        runOperation("Adding detail") { base, _ in
            let out = MeshTools.subdivide(base, only: only)
            return (out, "\(out.triangleCount.formatted()) triangles")
        }
    }

    func flip() {
        let labels = edits.labels
        runOperation("Mirroring") { base, frame in (MeshTools.flip(base, frame: frame), nil) } after: { [weak self] in
            guard let self else { return }
            let frame = self.frame
            self.restoring = true
            self.edits.labels = labels.map { item in
                var out = item
                out.position = MeshTools.mirrorPoint(item.position, frame: frame)
                out.normal = MeshTools.mirrorDirection(item.normal, frame: frame)
                return out
            }
            self.restoring = false
        }
    }

    func symmetrize(keepRight: Bool) {
        runOperation("Mirroring") { base, frame in
            (MeshTools.symmetrize(base, frame: frame, keepRight: keepRight), "Both sides now match")
        }
    }

    func deleteSelection() {
        let picked = selection
        guard !picked.isEmpty else { return }
        runOperation("Deleting") { base, _ in
            (MeshTools.deleteTriangles(base, picked), "Deleted \(picked.count.formatted()) triangles")
        }
    }

    func keepSelection() {
        let picked = selection
        guard !picked.isEmpty else { return }
        runOperation("Keeping") { base, _ in (MeshTools.keepOnly(base, picked), nil) }
    }

    func resetGeometry() {
        guard let original, hasGeometryEdits else { return }
        runOperation("Resetting") { _, _ in (original, "Back to the original scan") } after: { [weak self] in
            guard let self else { return }
            self.restoring = true
            self.edits.geometryRevision = 0
            self.restoring = false
        }
    }

    // MARK: Transform

    /// Turns the model about an axis of the shown frame (0 x, 1 y, 2 z).
    func rotate(axis: Int, radians: Float) {
        guard radians.isFinite, radians != 0 else { return }
        if axis == 1 {
            var yaw = edits.yawDegrees + radians * 180 / .pi
            while yaw > 180 { yaw -= 360 }
            while yaw < -180 { yaw += 360 }
            edits.yawDegrees = yaw
            return
        }
        var unit = SIMD3<Float>(0, 0, 0)
        unit[axis] = 1
        let yaw = MeshOps.rotationY(degrees: edits.yawDegrees)
        let turn = simd_quatf(angle: radians, axis: unit)
        edits.tiltRotation = yaw.inverse * turn * yaw * edits.tiltRotation
    }

    func stretch(axis: Int, by factor: Float) {
        guard factor.isFinite, factor > 0 else { return }
        var s = edits.stretch
        s[axis] = min(max(s[axis] * factor, 0.1), 10)
        edits.stretch = s
    }

    func resetTransform() {
        var next = edits
        next.yawDegrees = 0
        next.tilt = SIMD4(0, 0, 0, 1)
        next.stretch = SIMD3(1, 1, 1)
        edits = next
    }

    func resetTilt() {
        edits.tilt = SIMD4(0, 0, 0, 1)
    }

    // MARK: Labels

    /// Adds a label at a point tapped on the shown model.
    func placeLabel(kind: LabelItem.Kind, text: String, hex: String, size: Float,
                    at point: SIMD3<Float>, normal: SIMD3<Float>) {
        let basePoint = frame.invert(point)
        let baseNormal = frame.invertNormal(normal)
        edits.labels.append(LabelItem(kind: kind, text: text, hex: hex, position: basePoint, normal: baseNormal, size: size))
    }

    func export(_ format: ExportFormat) async throws -> URL {
        guard let display else { throw MeshImportError.empty }
        let name = scan.name
        return try await Task.detached(priority: .userInitiated) {
            try Exporter.write(display, format: format, name: name)
        }.value
    }

    static func snapshot(_ model: CrispyModel, size: CGSize = CGSize(width: 600, height: 600)) -> UIImage {
        let scene = SceneBuilder.stage()
        scene.background.contents = UIColor(red: 0.09, green: 0.09, blue: 0.1, alpha: 1)
        scene.rootNode.addChildNode(SceneBuilder.node(for: model))
        let camera = SceneBuilder.camera(for: model.bounds)
        scene.rootNode.addChildNode(camera)
        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        return renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
    }
}

enum LengthFormat {
    static var usesFeet: Bool { Locale.current.measurementSystem == .us }

    static func string(_ meters: Float) -> String {
        if usesFeet {
            let inches = Double(meters) / 0.0254
            if inches >= 36 {
                let feet = Int(inches / 12)
                let rest = Int((inches - Double(feet) * 12).rounded())
                return rest == 12 ? "\(feet + 1) ft" : "\(feet) ft \(rest) in"
            }
            return inches >= 10 ? "\(Int(inches.rounded())) in" : String(format: "%.1f in", inches)
        }
        if meters >= 1 { return String(format: "%.2f m", meters) }
        if meters >= 0.1 { return "\(Int((meters * 100).rounded())) cm" }
        return String(format: "%.1f cm", meters * 100)
    }
}
