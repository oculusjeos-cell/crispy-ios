import AVFoundation
import Combine
import CoreImage
import Photos
import UIKit

struct LensOption: Identifiable, Hashable {
    let id: String
    let deviceID: String
    /// Zoom relative to the main (1x) camera, as shown on the button.
    let zoom: Double
    /// Digital zoom applied on that camera (2x on the main 48 MP sensor).
    let digitalZoom: CGFloat

    var label: String {
        if zoom < 0.95 { return String(format: "%.1g", zoom) }
        return abs(zoom - zoom.rounded()) < 0.15 ? "\(Int(zoom.rounded()))" : String(format: "%.1f", zoom)
    }
}

enum ProControl: String, CaseIterable, Identifiable {
    case iso, shutter, focus, whiteBalance, exposure
    var id: String { rawValue }
}

/// Runs the camera. Session work happens on `sessionQueue`; published values change on the main thread.
final class CameraController: NSObject, ObservableObject, @unchecked Sendable {
    @Published private(set) var isAvailable = false
    @Published private(set) var authorization = AVCaptureDevice.authorizationStatus(for: .video)
    @Published private(set) var lenses: [LensOption] = []
    @Published private(set) var lens: LensOption?
    @Published private(set) var rawLabel: String?
    @Published private(set) var isCapturing = false
    @Published private(set) var lastThumbnail: UIImage?
    @Published private(set) var histogram: [Float] = Array(repeating: 0, count: 48)
    @Published var toast: String?

    // Live exposure readout (auto or manual).
    @Published private(set) var iso: Float = 100
    @Published private(set) var shutter: Double = 1.0 / 120
    @Published private(set) var lensPosition: Float = 0.5
    @Published private(set) var temperature: Float = 5500
    @Published private(set) var isoRange: ClosedRange<Float> = 25...3200
    @Published private(set) var shutterRange: ClosedRange<Double> = (1.0 / 8000)...(1.0 / 2)
    @Published private(set) var biasRange: ClosedRange<Float> = -3...3
    @Published var bias: Float = 0

    @Published private(set) var manualExposure = false
    @Published private(set) var manualFocus = false
    @Published private(set) var manualWhiteBalance = false

    @Published var look: Look = Look(rawValue: UserDefaults.standard.string(forKey: "camera.look") ?? "") ?? .natural {
        didSet { UserDefaults.standard.set(look.rawValue, forKey: "camera.look") }
    }
    @Published var keepRAW = UserDefaults.standard.bool(forKey: "camera.keepRAW") {
        didSet { UserDefaults.standard.set(keepRAW, forKey: "camera.keepRAW") }
    }
    /// Pure sensor data (Bayer RAW, 12 MP) instead of Apple ProRAW (48 MP, multi frame).
    @Published var pureSensor = UserDefaults.standard.bool(forKey: "camera.pureSensor") {
        didSet { UserDefaults.standard.set(pureSensor, forKey: "camera.pureSensor"); refreshRAWLabel() }
    }

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "crispy.camera.session")
    private let videoQueue = DispatchQueue(label: "crispy.camera.video")
    private let developQueue = DispatchQueue(label: "crispy.camera.develop", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private var device: AVCaptureDevice?
    private var observers: [NSKeyValueObservation] = []
    private var configured = false
    private var frameCounter = 0
    private var pendingLook: [Int64: (Look, Bool)] = [:]
    private let pendingLock = NSLock()

    override init() {
        super.init()
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
    }

    // MARK: Lifecycle

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async { self?.authorization = granted ? .authorized : .denied }
                if granted { self?.startSession() }
            }
        default:
            DispatchQueue.main.async { self.authorization = AVCaptureDevice.authorizationStatus(for: .video) }
        }
    }

    func stop() {
        sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    private func startSession() {
        sessionQueue.async {
            if !self.configured { self.configure() }
            if self.configured, !self.session.isRunning { self.session.startRunning() }
        }
    }

    private func configure() {
        let options = Self.discoverLenses()
        guard let main = options.first(where: { $0.zoom == 1 }) ?? options.first,
              let mainDevice = AVCaptureDevice(uniqueID: main.deviceID) else {
            DispatchQueue.main.async { self.isAvailable = false; self.authorization = .authorized }
            return
        }
        session.beginConfiguration()
        session.sessionPreset = .photo
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        session.commitConfiguration()
        configured = true
        use(mainDevice, lens: main)
        DispatchQueue.main.async {
            self.lenses = options
            self.isAvailable = true
            self.authorization = .authorized
        }
    }

    static func discoverLenses() -> [LensOption] {
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .back).devices
        guard let wide = devices.first(where: { $0.deviceType == .builtInWideAngleCamera }) else { return [] }
        func fov(_ d: AVCaptureDevice) -> Double { Double(d.activeFormat.videoFieldOfView) * .pi / 180 }
        func zoom(_ d: AVCaptureDevice) -> Double {
            let raw = tan(fov(wide) / 2) / tan(fov(d) / 2)
            return raw < 0.95 ? 0.5 : (raw * 2).rounded() / 2
        }
        var options: [LensOption] = []
        for d in devices.sorted(by: { zoom($0) < zoom($1) }) {
            let z = d.deviceType == .builtInWideAngleCamera ? 1 : zoom(d)
            options.append(LensOption(id: "\(d.uniqueID)-1", deviceID: d.uniqueID, zoom: z, digitalZoom: 1))
            if d.deviceType == .builtInWideAngleCamera, d.activeFormat.videoMaxZoomFactor >= 2 {
                options.append(LensOption(id: "\(d.uniqueID)-2", deviceID: d.uniqueID, zoom: 2, digitalZoom: 2))
            }
        }
        // Keep one button per zoom level (a 2x telephoto beats the 2x crop).
        var seen = Set<Double>()
        return options.sorted { $0.zoom < $1.zoom || ($0.zoom == $1.zoom && $0.digitalZoom < $1.digitalZoom) }
            .filter { seen.insert($0.zoom).inserted }
    }

    func select(_ option: LensOption) {
        sessionQueue.async {
            guard let device = AVCaptureDevice(uniqueID: option.deviceID) else { return }
            self.use(device, lens: option)
        }
    }

    /// Must run on the session queue.
    private func use(_ newDevice: AVCaptureDevice, lens option: LensOption) {
        if newDevice != device {
            guard let newInput = try? AVCaptureDeviceInput(device: newDevice) else { return }
            session.beginConfiguration()
            if let input { session.removeInput(input) }
            if session.canAddInput(newInput) {
                session.addInput(newInput)
                input = newInput
                device = newDevice
            } else if let input {
                session.addInput(input)
            }
            configurePhotoOutput()
            session.commitConfiguration()
            observe(newDevice)
            setPreviewRotation()
        }
        if let device {
            try? device.lockForConfiguration()
            device.videoZoomFactor = min(option.digitalZoom, device.activeFormat.videoMaxZoomFactor)
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
            device.setExposureTargetBias(0, completionHandler: nil)
            device.unlockForConfiguration()
            let format = device.activeFormat
            DispatchQueue.main.async {
                self.lens = option
                self.manualExposure = false
                self.manualFocus = false
                self.manualWhiteBalance = false
                self.bias = 0
                self.isoRange = format.minISO...format.maxISO
                let minShutter = max(format.minExposureDuration.seconds, 1.0 / 16000)
                self.shutterRange = minShutter...max(minShutter * 2, min(format.maxExposureDuration.seconds, 1))
                self.biasRange = device.minExposureTargetBias...device.maxExposureTargetBias
            }
        }
        refreshRAWLabel()
    }

    private func configurePhotoOutput() {
        guard let device else { return }
        photoOutput.maxPhotoQualityPrioritization = .quality
        if photoOutput.isAppleProRAWSupported { photoOutput.isAppleProRAWEnabled = true }
        let largest = device.activeFormat.supportedMaxPhotoDimensions.max { $0.width * $0.height < $1.width * $1.height }
        if let largest { photoOutput.maxPhotoDimensions = largest }
    }

    private func rawFormat() -> OSType? {
        let formats = photoOutput.availableRawPhotoPixelFormatTypes
        let proRAW = formats.first { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        let bayer = formats.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
        return pureSensor ? (bayer ?? proRAW) : (proRAW ?? bayer)
    }

    private func refreshRAWLabel() {
        sessionQueue.async {
            let formats = self.photoOutput.availableRawPhotoPixelFormatTypes
            let hasProRAW = formats.contains { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
            let hasBayer = formats.contains { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
            let label: String? = (self.pureSensor && hasBayer) ? "RAW" : hasProRAW ? "ProRAW" : hasBayer ? "RAW" : nil
            DispatchQueue.main.async { self.rawLabel = label }
        }
    }

    private func observe(_ device: AVCaptureDevice) {
        observers = [
            device.observe(\.iso, options: [.initial, .new]) { [weak self] d, _ in
                let v = d.iso
                DispatchQueue.main.async { self?.iso = v }
            },
            device.observe(\.exposureDuration, options: [.initial, .new]) { [weak self] d, _ in
                let v = d.exposureDuration.seconds
                DispatchQueue.main.async { if v.isFinite, v > 0 { self?.shutter = v } }
            },
            device.observe(\.lensPosition, options: [.initial, .new]) { [weak self] d, _ in
                let v = d.lensPosition
                DispatchQueue.main.async { self?.lensPosition = v }
            },
            device.observe(\.deviceWhiteBalanceGains, options: [.initial, .new]) { [weak self] d, _ in
                let gains = Self.clamped(d.deviceWhiteBalanceGains, max: d.maxWhiteBalanceGain)
                let t = d.temperatureAndTintValues(for: gains).temperature
                DispatchQueue.main.async { if t.isFinite { self?.temperature = t } }
            },
        ]
    }

    // MARK: Manual controls

    private func configureDevice(_ change: @escaping (AVCaptureDevice) -> Void) {
        sessionQueue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            change(device)
            device.unlockForConfiguration()
        }
    }

    func setISO(_ value: Float) {
        manualExposure = true
        configureDevice { d in
            guard d.isExposureModeSupported(.custom) else { return }
            let iso = min(max(value, d.activeFormat.minISO), d.activeFormat.maxISO)
            d.setExposureModeCustom(duration: AVCaptureDevice.currentExposureDuration, iso: iso, completionHandler: nil)
        }
    }

    func setShutter(_ seconds: Double) {
        manualExposure = true
        configureDevice { d in
            guard d.isExposureModeSupported(.custom) else { return }
            let lo = d.activeFormat.minExposureDuration.seconds, hi = d.activeFormat.maxExposureDuration.seconds
            let duration = CMTime(seconds: min(max(seconds, lo), hi), preferredTimescale: 1_000_000_000)
            d.setExposureModeCustom(duration: duration, iso: AVCaptureDevice.currentISO, completionHandler: nil)
        }
    }

    func setBias(_ value: Float) {
        bias = value
        configureDevice { d in
            d.setExposureTargetBias(min(max(value, d.minExposureTargetBias), d.maxExposureTargetBias), completionHandler: nil)
        }
    }

    func setFocus(_ position: Float) {
        manualFocus = true
        configureDevice { d in
            guard d.isLockingFocusWithCustomLensPositionSupported else { return }
            d.setFocusModeLocked(lensPosition: min(max(position, 0), 1), completionHandler: nil)
        }
    }

    func setTemperature(_ kelvin: Float) {
        manualWhiteBalance = true
        configureDevice { d in
            guard d.isWhiteBalanceModeSupported(.locked) else { return }
            let values = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: kelvin, tint: 0)
            let gains = Self.clamped(d.deviceWhiteBalanceGains(for: values), max: d.maxWhiteBalanceGain)
            d.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
        }
    }

    func resetToAuto(_ control: ProControl) {
        switch control {
        case .iso, .shutter:
            manualExposure = false
            configureDevice { d in
                if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            }
        case .focus:
            manualFocus = false
            configureDevice { d in if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus } }
        case .whiteBalance:
            manualWhiteBalance = false
            configureDevice { d in
                if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            }
        case .exposure:
            setBias(0)
        }
    }

    func resetAll() {
        for control in ProControl.allCases { resetToAuto(control) }
    }

    /// Focus and meter on a point given in capture device coordinates (0...1).
    func focus(at point: CGPoint) {
        let manualExposure = self.manualExposure, manualFocus = self.manualFocus
        configureDevice { d in
            if !manualFocus, d.isFocusPointOfInterestSupported, d.isFocusModeSupported(.autoFocus) {
                d.focusPointOfInterest = point
                d.focusMode = .autoFocus
            }
            if !manualExposure, d.isExposurePointOfInterestSupported, d.isExposureModeSupported(.autoExpose) {
                d.exposurePointOfInterest = point
                d.exposureMode = .autoExpose
            }
            d.isSubjectAreaChangeMonitoringEnabled = true
        }
    }

    static func clamped(_ gains: AVCaptureDevice.WhiteBalanceGains, max maxGain: Float) -> AVCaptureDevice.WhiteBalanceGains {
        var g = gains
        g.redGain = min(max(g.redGain, 1), maxGain)
        g.greenGain = min(max(g.greenGain, 1), maxGain)
        g.blueGain = min(max(g.blueGain, 1), maxGain)
        return g
    }

    // MARK: Capture

    func capture() {
        guard isAvailable, !isCapturing else { return }
        isCapturing = true
        let look = self.look, keepRAW = self.keepRAW
        let angle = Self.captureAngle(for: UIDevice.current.orientation)
        sessionQueue.async {
            let settings: AVCapturePhotoSettings
            if let raw = self.rawFormat() {
                settings = AVCapturePhotoSettings(rawPixelFormatType: raw)
            } else {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                settings.photoQualityPrioritization = .balanced
            }
            settings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
            if let connection = self.photoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
            self.pendingLock.lock()
            self.pendingLook[settings.uniqueID] = (look, keepRAW)
            self.pendingLock.unlock()
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    static func captureAngle(for orientation: UIDeviceOrientation) -> CGFloat {
        switch orientation {
        case .landscapeLeft: 0
        case .landscapeRight: 180
        case .portraitUpsideDown: 270
        default: 90
        }
    }

    private func setPreviewRotation() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: .crispyPreviewNeedsRotation, object: nil) }
    }

    private func finishCapture(thumbnail: CGImage?, message: String?) {
        DispatchQueue.main.async {
            self.isCapturing = false
            if let thumbnail { self.lastThumbnail = UIImage(cgImage: thumbnail) }
            if let message { self.toast = message }
        }
    }
}

extension Notification.Name {
    static let crispyPreviewNeedsRotation = Notification.Name("crispyPreviewNeedsRotation")
}

extension CameraController: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        DispatchQueue.main.async { NotificationCenter.default.post(name: .crispyShutterFired, object: nil) }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        pendingLock.lock()
        let pending = pendingLook.removeValue(forKey: photo.resolvedSettings.uniqueID)
        pendingLock.unlock()
        let (look, keepRAW) = pending ?? (Look.natural, false)
        guard error == nil, let data = photo.fileDataRepresentation() else {
            finishCapture(thumbnail: nil, message: "That shot didn't come through. Try again.")
            return
        }
        let isRaw = photo.isRawPhoto
        developQueue.async {
            do {
                let processed = isRaw ? try RawDeveloper.develop(data, look: look) : data
                let thumbnail = RawDeveloper.thumbnail(processed)
                // The thumbnail shows right away; saving finishes in the background.
                self.finishCapture(thumbnail: thumbnail, message: nil)
                PhotoSaver.save(processed, raw: isRaw && keepRAW ? data : nil) { error in
                    if let error { DispatchQueue.main.async { self.toast = error } }
                }
            } catch {
                self.finishCapture(thumbnail: nil, message: "Couldn't develop that photo.")
            }
        }
    }
}

extension Notification.Name {
    static let crispyShutterFired = Notification.Name("crispyShutterFired")
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        frameCounter += 1
        guard frameCounter % 6 == 0, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let bins = Histogram.luma(pixelBuffer, bins: 48)
        DispatchQueue.main.async { self.histogram = bins }
    }
}

enum Histogram {
    /// Brightness histogram from the Y plane of a 420 buffer, normalized so the tallest bin is 1.
    static func luma(_ buffer: CVPixelBuffer, bins: Int) -> [Float] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) > 0, let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else {
            return Array(repeating: 0, count: bins)
        }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        var counts = [Float](repeating: 0, count: bins)
        let step = 8
        var y = 0
        while y < height {
            var x = 0
            let row = pixels + y * rowBytes
            while x < width {
                counts[Int(row[x]) * bins / 256] += 1
                x += step
            }
            y += step
        }
        return normalized(counts)
    }

    static func normalized(_ counts: [Float]) -> [Float] {
        let peak = counts.max() ?? 0
        guard peak > 0 else { return counts }
        return counts.map { sqrt($0 / peak) }
    }
}
