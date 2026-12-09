import SwiftUI

enum ScanRoute: Identifiable {
    case capture(Scan), build(Scan), edit(Scan)

    var id: String {
        switch self {
        case .capture(let s): "capture-\(s.id)"
        case .build(let s): "build-\(s.id)"
        case .edit(let s): "edit-\(s.id)"
        }
    }
}

struct ScanHomeView: View {
    @ObservedObject var store: ScanStore
    var onCamera: (CameraMode) -> Void

    @State private var route: ScanRoute?
    @State private var toast: String?
    @State private var showTips = false
    @State private var renaming: Scan?
    @State private var draftName = ""
    @State private var deleting: Scan?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    HStack(spacing: 12) {
                        modeCard(.object)
                        modeCard(.car)
                    }
                    tipsCard
                    if !store.scans.isEmpty {
                        CapsLabel("Your scans").padding(.top, 6)
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                            ForEach(store.scans) { scan in scanCard(scan) }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 20)
            }
            ModeSwitch(selected: .scan) { tab in if let mode = tab.cameraMode { onCamera(mode) } }
                .padding(.vertical, 10)
        }
        .background(Theme.background.ignoresSafeArea())
        .overlay(alignment: .top) {
            if let toast {
                ToastView(text: toast).padding(.top, 8)
                    .task(id: toast) {
                        try? await Task.sleep(for: .seconds(2.6))
                        withAnimation { self.toast = nil }
                    }
            }
        }
        .fullScreenCover(item: $route) { route in destination(route) }
        .confirmationDialog("Delete \(deleting?.name ?? "this model")?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let scan = deleting { store.delete(scan) }
                deleting = nil
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $draftName)
            Button("Save") {
                if var scan = renaming, !draftName.trimmingCharacters(in: .whitespaces).isEmpty {
                    scan.name = draftName
                    store.save(scan)
                }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("3D Scan").font(.system(size: 34, weight: .heavy, design: .rounded))
            Text("Turn real things into models you can paint, print and drop into AR.")
                .font(.system(size: 15, design: .rounded)).foregroundStyle(Theme.secondaryText)
        }
    }

    private func modeCard(_ mode: CaptureMode) -> some View {
        Button {
            start(mode)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: mode.symbol)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Theme.accentSoft))
                Text(mode == .car ? "Scan a car" : "Scan an object")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text(mode.blurb)
                    .font(.system(size: 13, design: .rounded))
                    .foregroundStyle(Theme.secondaryText)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 26, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(Theme.hairline))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("scan.\(mode.rawValue)")
    }

    private var tipsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { showTips.toggle() }
            } label: {
                HStack {
                    Image(systemName: "lightbulb").foregroundStyle(Theme.accent)
                    Text("Getting a great car scan").font(.system(size: 16, weight: .bold, design: .rounded))
                    Spacer()
                    Image(systemName: "chevron.down").rotationEffect(.degrees(showTips ? 180 : 0))
                        .foregroundStyle(Theme.secondaryText)
                }
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            if showTips {
                VStack(alignment: .leading, spacing: 8) {
                    tip("cloud.sun", "Scan on a cloudy day or in open shade. Direct sun makes hard reflections.")
                    tip("sparkles", "Shiny paint, glass and chrome reflect the world, so those spots can look rough. A dusty or matte car scans best.")
                    tip("figure.walk", "Walk slowly and keep the same distance. Three laps: low, waist height, then up high.")
                    tip("car.side", "Give yourself room on every side, and park away from other cars.")
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Theme.card))
    }

    private func tip(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).frame(width: 22).foregroundStyle(Theme.accent)
            Text(text).font(.system(size: 14, design: .rounded)).foregroundStyle(.white.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func scanCard(_ scan: Scan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                open(scan)
            } label: {
                ScanThumbnail(scan: scan, store: store)
                    .frame(height: 150)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .contextMenu { cardMenu(scan) }
            .accessibilityIdentifier(scan.isSample ? "sampleScan" : "scanCard")
            HStack(spacing: 6) {
                Text(scan.name).font(.system(size: 15, weight: .bold, design: .rounded)).lineLimit(1)
                Spacer(minLength: 4)
                statusBadge(scan)
                Menu { cardMenu(scan) } label: {
                    Image(systemName: "ellipsis").font(.system(size: 15, weight: .bold))
                        .frame(width: 32, height: 28)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Options for \(scan.name)")
                .accessibilityIdentifier("scanMenu")
            }
            .foregroundStyle(.white)
            .padding(.leading, 4)
        }
    }

    @ViewBuilder
    private func cardMenu(_ scan: Scan) -> some View {
        Button { draftName = scan.name; renaming = scan } label: { Label("Rename", systemImage: "pencil") }
        if !scan.isSample {
            Button(role: .destructive) { deleting = scan } label: { Label("Delete", systemImage: "trash") }
        }
    }

    @ViewBuilder
    private func statusBadge(_ scan: Scan) -> some View {
        switch scan.status {
        case .ready:
            Image(systemName: scan.mode.symbol).font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
        case .captured, .building:
            CapsLabel("Build", color: Theme.accent)
        case .failed:
            CapsLabel("Retry", color: .red)
        }
    }

    private func start(_ mode: CaptureMode) {
        guard CaptureSupport.isSupported else {
            toast = "3D scanning needs an iPhone with LiDAR. Try the sample coupe below."
            return
        }
        route = .capture(store.newScan(mode: mode))
    }

    private func open(_ scan: Scan) {
        switch scan.status {
        case .ready: route = .edit(scan)
        case .captured, .building, .failed:
            if CaptureSupport.isSupported { route = .build(scan) } else { toast = "Building models needs an iPhone with LiDAR." }
        }
    }

    @ViewBuilder
    private func destination(_ route: ScanRoute) -> some View {
        switch route {
        case .capture(let scan):
            #if targetEnvironment(simulator)
            Color.black.onAppear { self.route = nil }
            #else
            CaptureFlowView(scan: scan, store: store, onDone: { count in
                var captured = scan
                captured.photoCount = count
                captured.status = .captured
                store.save(captured)
                self.route = .build(captured)
            }, onCaptured: { count in
                var captured = scan
                captured.photoCount = count
                captured.status = .captured
                captured.failure = nil
                store.save(captured)
                self.route = .build(captured)
            }, onCancel: {
                store.discard(scan)
                self.route = nil
            })
            #endif
        case .build(let scan):
            ReconstructView(scan: scan, store: store, onReady: { ready in
                self.route = .edit(ready)
            }, onClose: { self.route = nil })
        case .edit(let scan):
            EditorView(scan: scan, store: store) { self.route = nil }
        }
    }
}

struct ScanThumbnail: View {
    let scan: Scan
    @ObservedObject var store: ScanStore
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.16), Color(white: 0.07)], startPoint: .top, endPoint: .bottom)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: scan.mode.symbol).font(.system(size: 30)).foregroundStyle(.white.opacity(0.3))
            }
        }
        .task(id: store.thumbnailVersion) { load() }
    }

    private func load() {
        if let saved = store.thumbnail(for: scan) {
            image = saved
        } else if scan.isSample {
            let rendered = EditorModel.snapshot(EditPipeline.model(SampleModels.coupe(), edits: scan.edits))
            store.saveThumbnail(rendered, for: scan)
            image = rendered
        } else if let photo = firstPhoto() {
            image = photo
        }
    }

    private func firstPhoto() -> UIImage? {
        let files = (try? FileManager.default.contentsOfDirectory(at: store.imagesFolder(for: scan), includingPropertiesForKeys: nil)) ?? []
        let photos = files.filter { ["heic", "jpg", "jpeg", "png"].contains($0.pathExtension.lowercased()) }.sorted { $0.path < $1.path }
        guard let middle = photos.isEmpty ? nil : photos[photos.count / 2],
              let data = try? Data(contentsOf: middle), let thumb = RawDeveloper.thumbnail(data, maxPixel: 500) else { return nil }
        return UIImage(cgImage: thumb)
    }
}
