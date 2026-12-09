import CoreImage
import MetalKit
import SwiftUI

/// Draws camera frames with the scene look applied, so the viewfinder shows what the photo will look like.
final class LiveLookView: MTKView {
    private let commandQueue: MTLCommandQueue?
    private let ciContext: CIContext?
    private let lock = NSLock()
    private var pending: CIImage?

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

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Called from the video queue with each processed frame.
    func display(_ image: CIImage) {
        lock.lock()
        pending = image
        lock.unlock()
        DispatchQueue.main.async { self.setNeedsDisplay() }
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
        if let image {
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
