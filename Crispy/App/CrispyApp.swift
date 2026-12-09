import SwiftUI

@main
struct CrispyApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}

struct RootView: View {
    @StateObject private var camera = CameraController()
    @StateObject private var store = ScanStore()
    @State private var isScan = ProcessInfo.processInfo.arguments.contains("-startInScan")

    var body: some View {
        ZStack {
            if isScan {
                ScanHomeView(store: store) { mode in
                    camera.setMode(mode)
                    switchTo(scan: false)
                }
                    .transition(.opacity)
            } else {
                CameraView(camera: camera) { switchTo(scan: true) }
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: isScan)
        .statusBarHidden(!isScan)
    }

    private func switchTo(scan: Bool) {
        guard scan != isScan else { return }
        // The 3D scanner needs the camera to itself.
        if scan { camera.stop() } else { camera.start() }
        isScan = scan
    }
}
