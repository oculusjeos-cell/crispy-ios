import CoreImage
import MetalKit
import SwiftUI

/// Draws camera frames with the scene look applied, so the viewfinder shows what the photo will look like.
final class LiveLookView: MTKView {
    private let commandQueue: MTLCommandQueue?
    private let ciContext: CIContext?
    private let lock = NSLock()
    private var pending: CIImage?
    private var lastFrame = CACurrentMediaTime()
    private var watchdog: Timer?
    /// When frames stop coming (the camera is busy taking a photo), fade out so the live preview underneath
    /// keeps moving instead of a frozen picture. Off for the backdrop.
    var hidesWhenStalled = true
    /// Backdrop mode: where the sharp picture sits on screen, in points. The blurred copy is drawn there at the
    /// same scale and its edges run on past it, so the bars look like the scene continuing behind them.
    var placement: CGRect? {
        didSet { if placement != oldValue { setNeedsDisplay() } }
    }

    init() {
        let device = MTLCreateSystemDefaultDevice()
        commandQueue = device?.makeCommandQueue()
        ciContext = device.map { CIContext(mtlDevice: $0, options: [.cacheIntermediates: false]) }
        super.init(frame: .zero, device: device)
        framebufferOnly = false
        colorPixelFormat = .bgra8Unorm
        isPaused = true
        enableSetNeedsDisplay = true
        isOpaque = false
        backgroundColor = .clear
        contentMode = .scaleAspectFill
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        watchdog?.invalidate()
        watchdog = nil
        guard window != nil, hidesWhenStalled else { return }
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            let stalled = CACurrentMediaTime() - self.lastFrame > 0.15
            let target: CGFloat = stalled ? 0 : 1
            if self.alpha != target { UIView.animate(withDuration: 0.12) { self.alpha = target } }
        }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Called from the video queue with each processed frame.
    func display(_ image: CIImage) {
        lock.lock()
        pending = image
        lock.unlock()
        DispatchQueue.main.async {
            self.lastFrame = CACurrentMediaTime()
            self.setNeedsDisplay()
        }
    }

    func clear() {
        lock.lock()
        pending = nil
        lock.unlock()
        DispatchQueue.main.async { self.setNeedsDisplay() }
    }

    override func draw(_ rect: CGRect) {
        lock.lock()
        let image = pending
        lock.unlock()
        guard let drawable = currentDrawable, let buffer = commandQueue?.makeCommandBuffer(), let ciContext else { return }
        let size = drawableSize
        let target: CIImage
        if let image, let placement, bounds.width > 0 {
            target = Self.place(image, in: placement, viewHeight: bounds.height, scale: size.width / bounds.width, into: size)
        } else if let image {
            target = Self.aspectFill(image, into: size)
        } else {
            target = CIImage(color: .clear).cropped(to: CGRect(origin: .zero, size: size))
        }
        Self.render(target, context: ciContext, texture: drawable.texture, commandBuffer: buffer)
        buffer.present(drawable)
        buffer.commit()
    }

    /// Scales and centers an image so it fills `size`, like the camera preview does.
    static func aspectFill(_ image: CIImage, into size: CGSize) -> CIImage {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return image }
        let scale = max(size.width / e.width, size.height / e.height)
        let w = e.width * scale, h = e.height * scale
        let t = CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: (size.width - w) / 2, y: (size.height - h) / 2))
        return image.transformed(by: t).cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Small, soft copy of a camera frame for the backdrop (cheap to make every other frame).
    static func backdrop(_ frame: CIImage) -> CIImage {
        let e = frame.extent
        guard e.width > 0 else { return frame }
        let s = 96 / e.width
        let small = frame.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: s, y: s)))
        let box = CGRect(x: 0, y: 0, width: e.width * s, height: e.height * s)
        return small.clampedToExtent().applyingGaussianBlur(sigma: 2.5).cropped(to: box)
    }

    /// Puts `image` over `rect` (points, top-left origin) and lets its edge pixels run on to fill `size`.
    static func place(_ image: CIImage, in rect: CGRect, viewHeight: CGFloat, scale: CGFloat, into size: CGSize) -> CIImage {
        let e = image.extent
        guard e.width > 0, e.height > 0, rect.width > 0 else { return image }
        let k = rect.width * scale / e.width
        // Core Image is y-up; the render flips, so the top of the screen is y = size.height.
        let x = rect.minX * scale
        let y = (viewHeight - rect.maxY) * scale
        let t = CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: k, y: k))
            .concatenating(CGAffineTransform(translationX: x, y: y))
        return image.clampedToExtent().transformed(by: t).cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Renders upright into a Metal texture (whose first row is the top).
    @discardableResult
    static func render(_ image: CIImage, context: CIContext, texture: MTLTexture, commandBuffer: MTLCommandBuffer?) -> CIRenderTask? {
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: commandBuffer)
        destination.isFlipped = true
        destination.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        return try? context.startTask(toRender: image, to: destination)
    }
}

struct LiveLookLayer: UIViewRepresentable {
    let camera: CameraController

    func makeUIView(context: Context) -> LiveLookView {
        let view = LiveLookView()
        view.isUserInteractionEnabled = false
        camera.liveView = view
        return view
    }

    func updateUIView(_ view: LiveLookView, context: Context) {
        if camera.liveView !== view { camera.liveView = view }
    }

    static func dismantleUIView(_ view: LiveLookView, coordinator: ()) {
        view.clear()
    }
}

/// The blurred full-screen picture behind the camera screen's see-through bars.
struct BackdropLayer: UIViewRepresentable {
    let camera: CameraController
    var placement: CGRect

    func makeUIView(context: Context) -> LiveLookView {
        let view = LiveLookView()
        view.hidesWhenStalled = false
        view.isUserInteractionEnabled = false
        view.contentScaleFactor = 1
        view.placement = placement
        camera.backdropView = view
        return view
    }

    func updateUIView(_ view: LiveLookView, context: Context) {
        view.placement = placement
        if camera.backdropView !== view { camera.backdropView = view }
    }

    static func dismantleUIView(_ view: LiveLookView, coordinator: ()) {
        view.clear()
    }
}
