import AVFoundation
import SwiftUI
import UIKit

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    func applyPortraitRotation() {
        if let connection = previewLayer.connection, connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyPortraitRotation()
    }
}

/// Gestures on the viewfinder, like the built in Camera app.
struct ViewfinderGestures {
    /// Tap: focus and meter here. Points are in the view and in capture device space.
    var onTap: (CGPoint, CGPoint) -> Void = { _, _ in }
    /// Press and hold: lock focus and exposure here.
    var onHold: (CGPoint, CGPoint) -> Void = { _, _ in }
    /// One finger vertical drag: exposure. Gives the drag so far, or nil when it ends.
    var onDrag: (CGFloat?) -> Void = { _ in }
    /// Pinch: zoom. Gives the scale so far, or nil when it ends.
    var onPinch: (CGFloat?) -> Void = { _ in }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var gestures: ViewfinderGestures

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.applyPortraitRotation()
        let c = context.coordinator

        let tap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.tapped(_:)))
        let hold = UILongPressGestureRecognizer(target: c, action: #selector(Coordinator.held(_:)))
        hold.minimumPressDuration = 0.5
        hold.allowableMovement = 12
        let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.panned(_:)))
        pan.maximumNumberOfTouches = 1
        let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.pinched(_:)))
        for g in [tap, hold, pan, pinch] as [UIGestureRecognizer] {
            g.delegate = c
            view.addGestureRecognizer(g)
        }
        tap.require(toFail: hold)

        c.view = view
        c.token = NotificationCenter.default.addObserver(
            forName: .crispyPreviewNeedsRotation, object: nil, queue: .main) { [weak view] _ in
            view?.applyPortraitRotation()
        }
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        context.coordinator.gestures = gestures
        view.applyPortraitRotation()
    }

    func makeCoordinator() -> Coordinator { Coordinator(gestures: gestures) }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var gestures: ViewfinderGestures
        weak var view: PreviewView?
        var token: NSObjectProtocol?

        init(gestures: ViewfinderGestures) { self.gestures = gestures }
        deinit { if let token { NotificationCenter.default.removeObserver(token) } }

        private func points(_ gesture: UIGestureRecognizer) -> (CGPoint, CGPoint)? {
            guard let view else { return nil }
            let point = gesture.location(in: view)
            return (point, view.previewLayer.captureDevicePointConverted(fromLayerPoint: point))
        }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let (point, device) = points(gesture) else { return }
            gestures.onTap(point, device)
        }

        @objc func held(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, let (point, device) = points(gesture) else { return }
            gestures.onHold(point, device)
        }

        @objc func panned(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .changed: gestures.onDrag(gesture.translation(in: view).y)
            case .ended, .cancelled, .failed: gestures.onDrag(nil)
            default: break
            }
        }

        @objc func pinched(_ gesture: UIPinchGestureRecognizer) {
            switch gesture.state {
            case .began, .changed: gestures.onPinch(gesture.scale)
            case .ended, .cancelled, .failed: gestures.onPinch(nil)
            default: break
            }
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer, let view else { return true }
            // Only mostly vertical drags change exposure.
            let v = pan.velocity(in: view)
            return abs(v.y) > abs(v.x)
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // Hold then drag adjusts the locked exposure without lifting the finger.
            (g is UILongPressGestureRecognizer && other is UIPanGestureRecognizer)
                || (g is UIPanGestureRecognizer && other is UILongPressGestureRecognizer)
        }
    }
}
