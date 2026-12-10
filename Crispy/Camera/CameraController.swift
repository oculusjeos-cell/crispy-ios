import AVFoundation
import Combine
import CoreImage
import Photos
import UIKit
import Vision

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
    case iso, shutter, exposure, focus, whiteBalance, tint
    var id: String { rawValue }
}

/// Runs the camera. Session work happens on `sessionQueue`; published values change on the main thread.
final class CameraController: NSObject, ObservableObject, @unchecked Sendable {
    @Published private(set) var isAvailable = false
    @Published private(set) var authorization = AVCaptureDevice.authorizationStatus(for: .video)
    @Published private(set) var lenses: [LensOption] = []
    @Published private(set) var lens: LensOption?
    @Published private(set) var isFront = false
    @Published private(set) var isCapturing = false
    /// Shots still being developed and saved in the background.
    @Published private(set) var developing = 0
    /// Night shot progress, 0...1, while frames are being taken.
    @Published private(set) var nightProgress: Double?
    @Published private(set) var lastThumbnail: UIImage?
    @Published private(set) var histogram: [Float] = Array(repeating: 0, count: 48)
    /// Focus peaking and zebra stripes, drawn over the viewfinder.
    @Published private(set) var overlay: CGImage?
    @Published var toast: String?

    // Mode and settings.
    @Published private(set) var mode: CameraMode = .photo
    @Published var settings = CameraSettings.load() {
        didSet {
            settings.save()
            zebrasOn = settings.zebras
            smartOn = settings.smart
            if !settings.smart { scene = .general }
            updateLive()
            if settings != oldValue { settingsChanged(from: oldValue) }
        }
    }
    @Published var look: Look = Look(rawValue: UserDefaults.standard.string(forKey: "camera.look") ?? "") ?? .natural {
        didSet { UserDefaults.standard.set(look.rawValue, forKey: "camera.look") }
    }

    // What this lens can do.
    @Published private(set) var megapixelOptions: [Int] = []
    /// The iPhone model, and how shots are taken and developed on this camera.
    let profile = DeviceProfile.current
    @Published private(set) var tuning = CaptureTuning(source: .processed, developMegapixels: 12, captureMegapixels: 12)
    @Published private(set) var lastTiming: ShotTiming?
    @Published private(set) var hasProRAW = false
    @Published private(set) var hasBayerRAW = false
    @Published private(set) var hasFlash = false
    @Published private(set) var frameRateOptions: [Int] = [24, 25, 30, 60]
    @Published private(set) var supportsHDRVideo = false
    @Published private(set) var supportsLog = false
    @Published private(set) var supportsProRes = false
    @Published private(set) var activeVideoLabel = ""

    // Live exposure readout (auto or manual).
    @Published private(set) var iso: Float = 100
    @Published private(set) var shutter: Double = 1.0 / 120
    @Published private(set) var lensPosition: Float = 0.5
    @Published private(set) var temperature: Float = 5500
    @Published private(set) var tint: Float = 0
    @Published private(set) var isoRange: ClosedRange<Float> = 25...3200
    @Published private(set) var shutterRange: ClosedRange<Double> = (1.0 / 8000)...(1.0 / 2)
    @Published private(set) var biasRange: ClosedRange<Float> = -3...3
    @Published private(set) var bias: Float = 0
    @Published private(set) var zoomFactor: CGFloat = 1
    @Published private(set) var zoomRange: ClosedRange<CGFloat> = 1...10

    @Published private(set) var manualExposure = false
    @Published private(set) var manualFocus = false
    @Published private(set) var manualWhiteBalance = false
    /// Focus and exposure held where the user pressed.
    @Published private(set) var aeafLocked = false
    /// Changes when tap focus gives up because the scene moved, so the view can clear its square.
    @Published private(set) var focusResetCount = 0

    // Video.
    @Published private(set) var isRecording = false
    @Published private(set) var recordingStarted: Date?

    /// The view asks for focus peaking only while it helps (manual focus).
    var wantsPeaking = false
    /// Viewfinder layer that shows the final look live.
    weak var liveView: LiveLookView?
    /// Full-screen blurred copy of the picture that shows through the see-through top and bottom bars.
    weak var backdropView: LiveLookView?
    private var liveActive = false
    private var liveIntensity: Float = 0.8
    private var liveEnhanced = true
    private var liveScene: SmartScene = .general

    /// What Smart mode sees right now (steady, without flicker).
    @Published private(set) var scene: SmartScene = .general {
        didSet { liveScene = scene }
    }
    private var stabilizer = SceneStabilizer()
    private var smartOn = true
    private var labelScores: (sky: Double, sunset: Double, night: Double) = (0, 0, 0)
    private var labeling = false
    private let labelQueue = DispatchQueue(label: "crispy.camera.labels", qos: .utility)
    private var zebrasOn = false

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "crispy.camera.session")
    private let videoQueue = DispatchQueue(label: "crispy.camera.video")
    private let developQueue = DispatchQueue(label: "crispy.camera.develop", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private var input: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var device: AVCaptureDevice?
    private var observers: [NSKeyValueObservation] = []
    private var subjectObserver: NSObjectProtocol?
    private var configured = false
    private var frameCounter = 0
    /// Set when the shutter fires: the next viewfinder frame becomes the thumbnail at once.
    private var thumbFromFeed = false
    private let thumbContext = CIContext(options: [.cacheIntermediates: false, .priorityRequestLow: true])
    private struct PendingShot {
        var format: PhotoFormat
        var look: Look
        var keepRAW: Bool
        var scene: SmartScene
        var intensity: Float
        var enhanced: Bool
        var tuning: CaptureTuning
        var started: CFTimeInterval
    }
    private var pending: [Int64: PendingShot] = [:]
    private let pendingLock = NSLock()
    private var nightJobs: [Int64: NightJob] = [:]

    /// One night shot: several frames taken one after another, then stacked.
    final class NightJob {
        let look: Look
        let keepRAW: Bool
        let intensity: Float
        let enhanced: Bool
        let count: Int
        let settings: CameraSettings
        var captured = 0
        var frames: [Data] = []
        var finished = 0
        init(look: Look, keepRAW: Bool, intensity: Float, enhanced: Bool, count: Int, settings: CameraSettings) {
            self.look = look
            self.keepRAW = keepRAW
            self.intensity = intensity
            self.enhanced = enhanced
            self.count = count
            self.settings = settings
        }
    }
    /// Exposure the lock was taken at; dragging while locked moves away from it.
    private var lockBase: (iso: Float, duration: CMTime)?
    private var lockedBias: Float = 0

    override init() {
        super.init()
        zebrasOn = settings.zebras
        smartOn = settings.smart
        updateLive()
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
        sessionQueue.async {
            if self.movieOutput.isRecording { self.movieOutput.stopRecording() }
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func startSession() {
        sessionQueue.async {
            if !self.configured { self.configure() }
            if self.configured, !self.session.isRunning { self.session.startRunning() }
        }
    }

    private func configure() {
        let options = Self.discoverLenses(front: false)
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
        RawDeveloper.warmUp()
        use(mainDevice, lens: main)
        DispatchQueue.main.async {
            self.lenses = options
            self.isAvailable = true
            self.authorization = .authorized
        }
    }

    static func discoverLenses(front: Bool) -> [LensOption] {
        if front {
            let devices = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInTrueDepthCamera, .builtInWideAngleCamera], mediaType: .video, position: .front).devices
            guard let d = devices.first else { return [] }
            return [LensOption(id: "\(d.uniqueID)-1", deviceID: d.uniqueID, zoom: 1, digitalZoom: 1)]
        }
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

    func flip() {
        guard !isRecording else { return }
        let front = !isFront
        sessionQueue.async {
            let options = Self.discoverLenses(front: front)
            guard let first = options.first(where: { $0.zoom == 1 }) ?? options.first,
                  let device = AVCaptureDevice(uniqueID: first.deviceID) else { return }
            DispatchQueue.main.async {
                self.isFront = front
                self.lenses = options
            }
            self.use(device, lens: first, front: front)
        }
    }

    /// Caches what the video queue needs to draw the live look. Main thread.
    private func updateLive() {
        let active = settings.liveLook && settings.smart && mode == .photo && settings.format == .crispy
        liveIntensity = settings.lookIntensity
        liveEnhanced = settings.enhanced
        if liveActive && !active { liveView?.clear() }
        liveActive = active
    }

    func setMode(_ newMode: CameraMode) {
        guard newMode != mode, !isRecording else { return }
        mode = newMode
        updateLive()
        sessionQueue.async { self.applyMode() }
    }

    /// Must run on the session queue.
    private func use(_ newDevice: AVCaptureDevice, lens option: LensOption, front: Bool? = nil) {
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
            session.commitConfiguration()
            observe(newDevice)
            applyMode()
            DispatchQueue.main.async { NotificationCenter.default.post(name: .crispyPreviewNeedsRotation, object: nil) }
        }
        if let device {
            try? device.lockForConfiguration()
            device.videoZoomFactor = min(option.digitalZoom, device.activeFormat.videoMaxZoomFactor)
            Self.setContinuousAuto(device)
            device.setExposureTargetBias(0, completionHandler: nil)
            device.isSubjectAreaChangeMonitoringEnabled = false
            device.unlockForConfiguration()
        }
        lockBase = nil
        DispatchQueue.main.async {
            self.lens = option
            self.manualExposure = false
            self.manualFocus = false
            self.manualWhiteBalance = false
            self.aeafLocked = false
            self.bias = 0
        }
        publishRanges()
    }

    private static func setContinuousAuto(_ device: AVCaptureDevice) {
        if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
        if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5) }
        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
    }

    /// Sets the session up for photo or video. Must run on the session queue.
    private func applyMode() {
        guard let device else { return }
        let settings = DispatchQueue.main.sync { self.settings }
        let mode = DispatchQueue.main.sync { self.mode }
        if mode == .photo {
            session.beginConfiguration()
            if session.outputs.contains(movieOutput) { session.removeOutput(movieOutput) }
            if let audioInput { session.removeInput(audioInput); self.audioInput = nil }
            session.automaticallyConfiguresCaptureDeviceForWideColor = true
            if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
            configurePhotoOutput(settings)
            session.commitConfiguration()
            DispatchQueue.main.async { self.activeVideoLabel = "" }
        } else {
            session.beginConfiguration()
            session.automaticallyConfiguresCaptureDeviceForWideColor = false
            if session.canSetSessionPreset(.inputPriority) { session.sessionPreset = .inputPriority }
            if !session.outputs.contains(movieOutput), session.canAddOutput(movieOutput) { session.addOutput(movieOutput) }
            if settings.recordAudio, audioInput == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
               let mic = AVCaptureDevice.default(for: .audio), let micInput = try? AVCaptureDeviceInput(device: mic),
               session.canAddInput(micInput) {
                session.addInput(micInput)
                audioInput = micInput
            } else if !settings.recordAudio, let audioInput {
                session.removeInput(audioInput)
                self.audioInput = nil
            }
            session.commitConfiguration()
            configureVideoFormat(device, settings: settings)
            session.beginConfiguration()
            configurePhotoOutput(settings)
            session.commitConfiguration()
        }
        configureConnections(settings)
        publishRanges()
    }

    private func configurePhotoOutput(_ settings: CameraSettings) {
        guard let device else { return }
        photoOutput.maxPhotoQualityPrioritization = .quality
        if photoOutput.isAppleProRAWSupported { photoOutput.isAppleProRAWEnabled = true }
        let largest = device.activeFormat.supportedMaxPhotoDimensions.max { $0.width * $0.height < $1.width * $1.height }
        if let largest { photoOutput.maxPhotoDimensions = largest }
        // Order matters: responsive capture needs zero shutter lag, fast capture needs responsive capture.
        if settings.zeroShutterLag {
            if photoOutput.isZeroShutterLagSupported { photoOutput.isZeroShutterLagEnabled = true }
            if photoOutput.isResponsiveCaptureSupported { photoOutput.isResponsiveCaptureEnabled = true }
        } else {
            if photoOutput.isFastCapturePrioritizationSupported { photoOutput.isFastCapturePrioritizationEnabled = false }
            if photoOutput.isResponsiveCaptureSupported { photoOutput.isResponsiveCaptureEnabled = false }
            if photoOutput.isZeroShutterLagSupported { photoOutput.isZeroShutterLagEnabled = false }
        }
        if photoOutput.isFastCapturePrioritizationSupported {
            photoOutput.isFastCapturePrioritizationEnabled = settings.processing == .speed
        }
    }

    /// Picks the device format for the video settings and applies frame rate and color. Session queue only.
    private func configureVideoFormat(_ device: AVCaptureDevice, settings: CameraSettings) {
        let formats = device.formats
        let specs = formats.map(Self.spec)
        guard let index = FormatPicker.pick(specs, resolution: settings.videoResolution,
                                            frameRate: settings.frameRate, color: settings.videoColor) else { return }
        let format = formats[index]
        let spec = specs[index]
        guard (try? device.lockForConfiguration()) != nil else { return }
        device.activeFormat = format
        let fps = Self.supportedFrameRate(settings.frameRate, in: format)
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        switch settings.videoColor {
        case .hdr where format.supportedColorSpaces.contains(.HLG_BT2020):
            device.activeColorSpace = .HLG_BT2020
        case .log where format.supportedColorSpaces.contains(.appleLog):
            device.activeColorSpace = .appleLog
        default:
            if format.supportedColorSpaces.contains(.P3_D65) { device.activeColorSpace = .P3_D65 }
            else if format.supportedColorSpaces.contains(.sRGB) { device.activeColorSpace = .sRGB }
        }
        Self.setContinuousAuto(device)
        device.unlockForConfiguration()

        let rates = FormatPicker.frameRates(specs, resolution: settings.videoResolution)
        let hdr = specs.contains { $0.supportsHDR && $0.width == spec.width }
        let log = specs.contains { $0.supportsLog }
        let color: String = device.activeColorSpace == .HLG_BT2020 ? "HDR" : device.activeColorSpace == .appleLog ? "LOG" : "SDR"
        let label = "\(spec.height >= 2160 ? "4K" : "\(spec.height)p") · \(fps) · \(color)"
        let proRes = movieOutput.availableVideoCodecTypes.contains(.proRes422)
        DispatchQueue.main.async {
            self.frameRateOptions = rates
            self.supportsHDRVideo = hdr
            self.supportsLog = log
            self.supportsProRes = proRes
            self.activeVideoLabel = label
        }
    }

    private static func spec(_ format: AVCaptureDevice.Format) -> FormatSpec {
        let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let top = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
        return FormatSpec(width: size.width, height: size.height, maxFrameRate: top,
                          supportsHDR: format.supportedColorSpaces.contains(.HLG_BT2020),
                          supportsLog: format.supportedColorSpaces.contains(.appleLog),
                          isBinned: format.isVideoBinned)
    }

    private static func supportedFrameRate(_ wanted: Int, in format: AVCaptureDevice.Format) -> Int {
        let ranges = format.videoSupportedFrameRateRanges
        if ranges.contains(where: { $0.minFrameRate <= Double(wanted) && Double(wanted) <= $0.maxFrameRate }) { return wanted }
        // Clamp into the range that comes closest, staying on whole frame rates inside it.
        guard let range = ranges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) else { return 30 }
        let lo = Int(range.minFrameRate.rounded(.up)), hi = Int(range.maxFrameRate.rounded(.down))
        return min(max(wanted, lo), max(lo, hi))
    }

    /// Rotation, mirroring, stabilization and codec. Session queue only.
    private func configureConnections(_ settings: CameraSettings) {
        let front = device?.position == .front
        if let c = videoOutput.connection(with: .video) {
            if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = front
            }
        }
        if let c = photoOutput.connection(with: .video), c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = front && settings.mirrorFront
        }
        guard session.outputs.contains(movieOutput), let c = movieOutput.connection(with: .video) else { return }
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = front && settings.mirrorFront
        }
        if c.isVideoStabilizationSupported, let format = device?.activeFormat {
            let wanted = Self.stabilizationMode(settings.stabilization)
            c.preferredVideoStabilizationMode = format.isVideoStabilizationModeSupported(wanted) ? wanted : .auto
        }
        let codec: AVVideoCodecType = switch settings.codec {
        case .hevc: .hevc
        case .h264: .h264
        case .proRes: .proRes422
        }
        let available = movieOutput.availableVideoCodecTypes
        let chosen = available.contains(codec) ? codec : (available.contains(.hevc) ? .hevc : available.first)
        if let chosen { movieOutput.setOutputSettings([AVVideoCodecKey: chosen], for: c) }
    }

    private static func stabilizationMode(_ s: Stabilization) -> AVCaptureVideoStabilizationMode {
        switch s {
        case .auto: .auto
        case .off: .off
        case .standard: .standard
        case .cinematic: .cinematic
        case .cinematicExtended: .cinematicExtended
        }
    }

    private func settingsChanged(from old: CameraSettings) {
        let videoChanged = old.videoResolution != settings.videoResolution || old.frameRate != settings.frameRate
            || old.videoColor != settings.videoColor || old.codec != settings.codec
            || old.stabilization != settings.stabilization || old.recordAudio != settings.recordAudio
        let photoChanged = old.zeroShutterLag != settings.zeroShutterLag || old.processing != settings.processing
            || old.mirrorFront != settings.mirrorFront
        if settings.recordAudio, !old.recordAudio || mode == .video { requestMicrophoneIfNeeded() }
        if old.megapixels != settings.megapixels || old.format != settings.format || old.processing != settings.processing {
            updateTuning()
        }
        guard configured, isAvailable, !isRecording else { return }
        if mode == .video, videoChanged || photoChanged {
            sessionQueue.async { self.applyMode() }
        } else if photoChanged {
            let s = settings
            sessionQueue.async {
                self.session.beginConfiguration()
                self.configurePhotoOutput(s)
                self.session.commitConfiguration()
                self.configureConnections(s)
            }
        }
    }

    /// Picks capture and develop sizes for this camera and readies the photo pipeline for them, so the first shot
    /// doesn't wait for allocations. Main thread.
    private func updateTuning() {
        let next = CaptureTuning.make(sizes: megapixelOptions, proRAW: hasProRAW, requested: settings.megapixels)
        if next != tuning { tuning = next }
        guard configured, isAvailable, mode == .photo else { return }
        let s = settings, t = next
        sessionQueue.async {
            guard self.session.isRunning, self.session.outputs.contains(self.photoOutput) else { return }
            let prepared = self.photoSettings(for: s, tuning: t)
            self.photoOutput.setPreparedPhotoSettingsArray([prepared], completionHandler: nil)
        }
    }

    func requestMicrophoneIfNeeded() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            guard granted, let self else { return }
            self.sessionQueue.async { if self.configured { self.applyMode() } }
        }
    }

    /// Publishes what the current lens and format can do. Session queue only.
    private func publishRanges() {
        guard let device else { return }
        let format = device.activeFormat
        let pixels = Set(format.supportedMaxPhotoDimensions.map { ExposureMath.megapixels(width: $0.width, height: $0.height) })
        let raws = photoOutput.availableRawPhotoPixelFormatTypes
        let proRAW = raws.contains { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        let bayer = raws.contains { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
        let flash = device.hasFlash
        let minShutter = max(format.minExposureDuration.seconds, 1.0 / 16000)
        let maxShutter = max(minShutter * 2, min(format.maxExposureDuration.seconds, 1))
        let zoomLo = device.minAvailableVideoZoomFactor
        let zoomHi = max(zoomLo + 0.01, min(device.maxAvailableVideoZoomFactor, 15))
        let biasLo = device.minExposureTargetBias, biasHi = device.maxExposureTargetBias
        DispatchQueue.main.async {
            defer { self.updateTuning() }
            self.megapixelOptions = pixels.sorted()
            self.hasProRAW = proRAW
            self.hasBayerRAW = bayer
            self.hasFlash = flash
            self.isoRange = format.minISO...format.maxISO
            self.shutterRange = minShutter...maxShutter
            self.biasRange = biasLo...biasHi
            self.zoomRange = zoomLo...zoomHi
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
            device.observe(\.videoZoomFactor, options: [.initial, .new]) { [weak self] d, _ in
                let v = d.videoZoomFactor
                DispatchQueue.main.async { self?.zoomFactor = v }
            },
            device.observe(\.deviceWhiteBalanceGains, options: [.initial, .new]) { [weak self] d, _ in
                let gains = Self.clamped(d.deviceWhiteBalanceGains, max: d.maxWhiteBalanceGain)
                let values = d.temperatureAndTintValues(for: gains)
                DispatchQueue.main.async {
                    if values.temperature.isFinite { self?.temperature = values.temperature }
                    if values.tint.isFinite { self?.tint = values.tint }
                }
            },
        ]
        if let subjectObserver { NotificationCenter.default.removeObserver(subjectObserver) }
        subjectObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.subjectAreaDidChangeNotification, object: device, queue: nil) { [weak self] _ in
            self?.subjectAreaChanged()
        }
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
        aeafLocked = false
        configureDevice { d in
            guard d.isExposureModeSupported(.custom) else { return }
            let iso = min(max(value, d.activeFormat.minISO), d.activeFormat.maxISO)
            d.setExposureModeCustom(duration: AVCaptureDevice.currentExposureDuration, iso: iso, completionHandler: nil)
        }
    }

    func setShutter(_ seconds: Double) {
        manualExposure = true
        aeafLocked = false
        configureDevice { d in
            guard d.isExposureModeSupported(.custom) else { return }
            let lo = d.activeFormat.minExposureDuration.seconds, hi = d.activeFormat.maxExposureDuration.seconds
            let duration = CMTime(seconds: min(max(seconds, lo), hi), preferredTimescale: 1_000_000_000)
            d.setExposureModeCustom(duration: duration, iso: AVCaptureDevice.currentISO, completionHandler: nil)
        }
    }

    /// Exposure compensation. While focus and exposure are locked it brightens or darkens the locked exposure.
    func setBias(_ value: Float) {
        let value = min(max(value, biasRange.lowerBound), biasRange.upperBound)
        bias = value
        let locked = aeafLocked && !manualExposure
        configureDevice { d in
            if locked, let base = self.lockBase, d.isExposureModeSupported(.custom) {
                let (iso, duration) = Self.exposure(base: base, ev: value, format: d.activeFormat)
                d.setExposureModeCustom(duration: duration, iso: iso, completionHandler: nil)
            } else {
                d.setExposureTargetBias(min(max(value, d.minExposureTargetBias), d.maxExposureTargetBias), completionHandler: nil)
            }
        }
    }

    /// Moves an exposure by some EV: ISO first (cleaner than blurring with a longer shutter), then shutter.
    static func exposure(base: (iso: Float, duration: CMTime), ev: Float, format: AVCaptureDevice.Format)
        -> (Float, CMTime) {
        let factor = pow(2, ev)
        var iso = base.iso * factor
        var seconds = base.duration.seconds
        if iso > format.maxISO {
            seconds *= Double(iso / format.maxISO)
            iso = format.maxISO
        } else if iso < format.minISO {
            seconds *= Double(iso / format.minISO)
            iso = format.minISO
        }
        seconds = min(max(seconds, format.minExposureDuration.seconds), format.maxExposureDuration.seconds)
        return (iso, CMTime(seconds: seconds, preferredTimescale: 1_000_000_000))
    }

    func setFocus(_ position: Float) {
        manualFocus = true
        configureDevice { d in
            guard d.isLockingFocusWithCustomLensPositionSupported else { return }
            d.setFocusModeLocked(lensPosition: min(max(position, 0), 1), completionHandler: nil)
        }
    }

    func setTemperature(_ kelvin: Float) { setWhiteBalance(temperature: kelvin, tint: tint) }

    func setTint(_ value: Float) { setWhiteBalance(temperature: temperature, tint: value) }

    private func setWhiteBalance(temperature: Float, tint: Float) {
        manualWhiteBalance = true
        self.temperature = temperature
        self.tint = tint
        configureDevice { d in
            guard d.isWhiteBalanceModeSupported(.locked) else { return }
            let values = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: temperature, tint: tint)
            let gains = Self.clamped(d.deviceWhiteBalanceGains(for: values), max: d.maxWhiteBalanceGain)
            d.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
        }
    }

    func setZoom(_ factor: CGFloat) {
        configureDevice { d in
            let lo = d.minAvailableVideoZoomFactor, hi = min(d.maxAvailableVideoZoomFactor, 15)
            d.videoZoomFactor = min(max(factor, lo), max(lo, hi))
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
        case .whiteBalance, .tint:
            manualWhiteBalance = false
            configureDevice { d in
                if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            }
        case .exposure:
            setBias(0)
        }
    }

    func resetAll() {
        manualExposure = false
        manualFocus = false
        manualWhiteBalance = false
        aeafLocked = false
        bias = 0
        lockBase = nil
        configureDevice { d in
            Self.setContinuousAuto(d)
            d.setExposureTargetBias(0, completionHandler: nil)
            d.isSubjectAreaChangeMonitoringEnabled = false
        }
    }

    /// Tap: focus and meter on a point (capture device coordinates, 0...1) until the scene changes.
    /// Hold (`lock`): the same, then keep focus and exposure there until the next tap.
    func focus(at point: CGPoint, lock: Bool) {
        let manualExposure = self.manualExposure, manualFocus = self.manualFocus
        aeafLocked = lock
        bias = 0
        lockBase = nil
        configureDevice { d in
            if !manualFocus, d.isFocusPointOfInterestSupported, d.isFocusModeSupported(.autoFocus) {
                d.focusPointOfInterest = point
                d.focusMode = .autoFocus
            }
            if !manualExposure, d.isExposurePointOfInterestSupported, d.isExposureModeSupported(.autoExpose) {
                d.exposurePointOfInterest = point
                d.exposureMode = .autoExpose
            }
            d.setExposureTargetBias(0, completionHandler: nil)
            d.isSubjectAreaChangeMonitoringEnabled = !lock
        }
        guard lock, !manualExposure else { return }
        // Once metering settles, remember the exposure so dragging can move it.
        sessionQueue.asyncAfter(deadline: .now() + 0.7) {
            guard let d = self.device, DispatchQueue.main.sync(execute: { self.aeafLocked }) else { return }
            self.lockBase = (d.iso, d.exposureDuration)
            if (try? d.lockForConfiguration()) != nil {
                if d.isExposureModeSupported(.locked) { d.exposureMode = .locked }
                d.unlockForConfiguration()
            }
        }
    }

    private func subjectAreaChanged() {
        sessionQueue.async {
            guard let d = self.device, DispatchQueue.main.sync(execute: { !self.aeafLocked }) else { return }
            let manualExposure = DispatchQueue.main.sync { self.manualExposure }
            let manualFocus = DispatchQueue.main.sync { self.manualFocus }
            guard (try? d.lockForConfiguration()) != nil else { return }
            if !manualFocus {
                if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            }
            if !manualExposure {
                if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            }
            d.isSubjectAreaChangeMonitoringEnabled = false
            d.unlockForConfiguration()
            DispatchQueue.main.async { self.focusResetCount += 1 }
        }
    }

    static func clamped(_ gains: AVCaptureDevice.WhiteBalanceGains, max maxGain: Float) -> AVCaptureDevice.WhiteBalanceGains {
        var g = gains
        g.redGain = min(max(g.redGain, 1), maxGain)
        g.greenGain = min(max(g.greenGain, 1), maxGain)
        g.blueGain = min(max(g.blueGain, 1), maxGain)
        return g
    }

    // MARK: Photo capture

    /// Most shots allowed to wait for developing at once; each 48 MP RAW holds a lot of memory.
    static let maxDeveloping = 3

    var canShoot: Bool { isAvailable && !isCapturing && developing < Self.maxDeveloping }

    func capture() {
        guard canShoot else { return }
        isCapturing = true
        let look = self.look, settings = self.settings
        let scene = settings.smart && !manualExposure && !manualWhiteBalance ? self.scene : .general
        let intensity = settings.smart ? settings.lookIntensity : 0, enhanced = settings.enhanced
        let angle = Self.captureAngle(for: UIDevice.current.orientation)
        let tuning = self.tuning, started = CACurrentMediaTime()
        if scene == .night && settings.format == .crispy {
            captureNight(look: look, settings: settings, angle: angle)
            return
        }
        sessionQueue.async {
            let photoSettings = self.photoSettings(for: settings, tuning: tuning)
            if let connection = self.photoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
            self.pendingLock.lock()
            self.pending[photoSettings.uniqueID] = PendingShot(format: settings.format, look: look, keepRAW: settings.keepRAW,
                                                               scene: scene, intensity: intensity, enhanced: enhanced,
                                                               tuning: tuning, started: started)
            self.pendingLock.unlock()
            self.photoOutput.capturePhoto(with: photoSettings, delegate: self)
        }
    }

    private func captureNight(look: Look, settings: CameraSettings, angle: CGFloat) {
        nightProgress = 0
        sessionQueue.async {
            let hasBayer = self.photoOutput.availableRawPhotoPixelFormatTypes.contains { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
            var frameSettings = settings
            frameSettings.format = hasBayer ? .bayerRAW : .crispy
            frameSettings.flash = .off
            let job = NightJob(look: look, keepRAW: settings.keepRAW, intensity: settings.lookIntensity, enhanced: settings.enhanced,
                               count: NightStacker.frameCount(sensorRAW: hasBayer), settings: frameSettings)
            if let connection = self.photoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
            self.captureNightFrame(job)
        }
    }

    /// Takes the next frame of a night shot. Session queue only.
    private func captureNightFrame(_ job: NightJob) {
        let frame = photoSettings(for: job.settings, tuning: nil)
        pendingLock.lock()
        nightJobs[frame.uniqueID] = job
        pendingLock.unlock()
        photoOutput.capturePhoto(with: frame, delegate: self)
    }

    /// Builds capture settings, falling back to a processed HEIF when a RAW format isn't available.
    private func photoSettings(for settings: CameraSettings, tuning: CaptureTuning?) -> AVCapturePhotoSettings {
        let raws = photoOutput.availableRawPhotoPixelFormatTypes
        let proRAW = raws.first { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        let bayer = raws.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
        let rawType: OSType? = switch settings.format {
        // Crispy develops ProRAW where the camera has it, otherwise Apple's fused photo gets the Crispy look.
        // (A single-frame Bayer RAW would be noisier and smaller than either.)
        case .crispy: tuning == nil ? (proRAW ?? bayer) : (tuning?.source == .proRAW ? proRAW : nil)
        case .proRAW: proRAW ?? bayer
        case .bayerRAW: bayer ?? proRAW
        case .heif, .jpeg: nil
        }
        let result: AVCapturePhotoSettings
        let isBayer: Bool
        if let rawType {
            result = AVCapturePhotoSettings(rawPixelFormatType: rawType)
            isBayer = AVCapturePhotoOutput.isBayerRAWPixelFormat(rawType)
        } else {
            let codec: AVVideoCodecType = settings.format == .jpeg ? .jpeg : .hevc
            let codecs = photoOutput.availablePhotoCodecTypes
            let chosen = codecs.contains(codec) ? codec : (codecs.first ?? .jpeg)
            result = AVCapturePhotoSettings(format: [AVVideoCodecKey: chosen])
            isBayer = false
        }
        if !isBayer {
            // Full multi-frame processing (Photonic Engine) for ProRAW and processed photos alike.
            let wanted: AVCapturePhotoOutput.QualityPrioritization = switch settings.processing {
            case .quality: .quality
            case .balanced: .balanced
            case .speed: .speed
            }
            let ceiling = photoOutput.maxPhotoQualityPrioritization
            result.photoQualityPrioritization = wanted.rawValue <= ceiling.rawValue ? wanted : ceiling
            if settings.format == .crispy, let tuning {
                result.maxPhotoDimensions = chosenDimensions(tuning.captureMegapixels)
            } else {
                result.maxPhotoDimensions = chosenDimensions(settings.megapixels)
            }
            let flash: AVCaptureDevice.FlashMode = switch settings.flash {
            case .off: .off
            case .auto: .auto
            case .on: .on
            }
            if photoOutput.supportedFlashModes.contains(flash) { result.flashMode = flash }
        }
        return result
    }

    private func chosenDimensions(_ megapixels: Int) -> CMVideoDimensions {
        let max = photoOutput.maxPhotoDimensions
        guard megapixels > 0, let device else { return max }
        let options = device.activeFormat.supportedMaxPhotoDimensions.filter {
            $0.width * $0.height <= max.width * max.height
        }
        let pick = options.min { a, b in
            abs(ExposureMath.megapixels(width: a.width, height: a.height) - megapixels)
                < abs(ExposureMath.megapixels(width: b.width, height: b.height) - megapixels)
        }
        return pick ?? max
    }

    static func captureAngle(for orientation: UIDeviceOrientation) -> CGFloat {
        switch orientation {
        case .landscapeLeft: 0
        case .landscapeRight: 180
        case .portraitUpsideDown: 270
        default: 90
        }
    }

    private func finishCapture(thumbnail: CGImage?, message: String?) {
        DispatchQueue.main.async {
            self.isCapturing = false
            if let thumbnail { self.lastThumbnail = UIImage(cgImage: thumbnail) }
            if let message { self.toast = message }
        }
    }

    // MARK: Video recording

    func toggleRecording() {
        isRecording ? stopRecording() : startRecording()
    }

    private func startRecording() {
        guard isAvailable, mode == .video else { return }
        let angle = Self.captureAngle(for: UIDevice.current.orientation)
        let torch = settings.flash == .on
        sessionQueue.async {
            guard self.session.outputs.contains(self.movieOutput), !self.movieOutput.isRecording,
                  let connection = self.movieOutput.connection(with: .video) else {
                DispatchQueue.main.async { self.toast = "Video isn't ready yet." }
                return
            }
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
            if torch, let d = self.device, d.hasTorch, d.isTorchModeSupported(.on), (try? d.lockForConfiguration()) != nil {
                d.torchMode = .on
                d.unlockForConfiguration()
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("crispy-\(UUID().uuidString).mov")
            self.movieOutput.startRecording(to: url, recordingDelegate: self)
            DispatchQueue.main.async {
                self.isRecording = true
                self.recordingStarted = Date()
            }
        }
    }

    private func stopRecording() {
        sessionQueue.async {
            if self.movieOutput.isRecording { self.movieOutput.stopRecording() }
            if let d = self.device, d.hasTorch, d.torchMode != .off, (try? d.lockForConfiguration()) != nil {
                d.torchMode = .off
                d.unlockForConfiguration()
            }
        }
    }
}

extension Notification.Name {
    static let crispyShutterFired = Notification.Name("crispyShutterFired")
    static let crispyPreviewNeedsRotation = Notification.Name("crispyPreviewNeedsRotation")
}

extension CameraController: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        videoQueue.async { self.thumbFromFeed = true }
        DispatchQueue.main.async { NotificationCenter.default.post(name: .crispyShutterFired, object: nil) }
    }

    /// The sensor is done: free the shutter for the next shot while this one finishes in the background.
    func photoOutput(_ output: AVCapturePhotoOutput, didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        pendingLock.lock()
        let job = nightJobs[resolvedSettings.uniqueID]
        if let job { job.captured += 1 }
        pendingLock.unlock()
        guard let job else {
            DispatchQueue.main.async { self.isCapturing = false }
            return
        }
        let progress = Double(job.captured) / Double(job.count)
        if job.captured < job.count {
            DispatchQueue.main.async { self.nightProgress = progress }
            sessionQueue.async { self.captureNightFrame(job) }
        } else {
            DispatchQueue.main.async {
                self.nightProgress = nil
                self.isCapturing = false
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        guard error != nil else { return }
        DispatchQueue.main.async {
            if self.nightProgress != nil {
                self.nightProgress = nil
                self.toast = "Night shot was interrupted. Try again."
            }
            self.isCapturing = false
        }
    }

    /// Collects night frames; when the last one arrives, stacks and saves them in the background.
    private func receiveNightFrame(_ job: NightJob, data: Data?) {
        pendingLock.lock()
        if let data { job.frames.append(data) }
        job.finished += 1
        let first = job.finished == 1
        let done = job.finished == job.count
        let frames = done ? job.frames : []
        pendingLock.unlock()
        if first, let data, let quick = RawDeveloper.thumbnail(data, fast: true) {
            DispatchQueue.main.async { self.lastThumbnail = UIImage(cgImage: quick) }
        }
        guard done else { return }
        guard !frames.isEmpty else {
            DispatchQueue.main.async { self.toast = "That night shot didn't come through. Try again." }
            return
        }
        DispatchQueue.main.async { self.developing += 1 }
        developQueue.async {
            defer { DispatchQueue.main.async { self.developing = max(0, self.developing - 1) } }
            do {
                let heic = try autoreleasepool { try NightStacker.develop(frames, look: job.look, intensity: job.intensity, enhanced: job.enhanced) }
                if let thumb = RawDeveloper.thumbnail(heic, fast: true) {
                    DispatchQueue.main.async { self.lastThumbnail = UIImage(cgImage: thumb) }
                }
                let middle = frames[frames.count / 2]
                PhotoSaver.save(heic, type: nil, raw: job.keepRAW ? middle : nil) { error in
                    if let error { DispatchQueue.main.async { self.toast = error } }
                }
            } catch {
                DispatchQueue.main.async { self.toast = "Couldn't develop that night shot." }
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        pendingLock.lock()
        let job = pending.removeValue(forKey: photo.resolvedSettings.uniqueID)
        let night = nightJobs.removeValue(forKey: photo.resolvedSettings.uniqueID)
        pendingLock.unlock()
        if let night {
            receiveNightFrame(night, data: error == nil ? photo.fileDataRepresentation() : nil)
            return
        }
        let shot = job ?? PendingShot(format: .crispy, look: .natural, keepRAW: false, scene: .general, intensity: 1, enhanced: true,
                                      tuning: tuning, started: CACurrentMediaTime())
        let format = shot.format, look = shot.look, keepRAW = shot.keepRAW, scene = shot.scene
        let intensity = shot.intensity, enhanced = shot.enhanced
        guard error == nil, let data = photo.fileDataRepresentation() else {
            finishCapture(thumbnail: nil, message: "That shot didn't come through. Try again.")
            return
        }
        let isRaw = photo.isRawPhoto
        let captured = CACurrentMediaTime() - shot.started
        // The thumbnail already came from the viewfinder; develop and save behind the scenes, on low GPU priority
        // so the live picture never stalls.
        DispatchQueue.main.async { self.developing += 1 }
        finishCapture(thumbnail: nil, message: nil)
        developQueue.async {
            defer { DispatchQueue.main.async { self.developing = max(0, self.developing - 1) } }
            do {
                if isRaw && format != .crispy {
                    // ProRAW or sensor RAW: keep the DNG exactly as captured.
                    PhotoSaver.save(data, type: "com.adobe.raw-image", raw: nil) { error in
                        if let error { DispatchQueue.main.async { self.toast = error } }
                    }
                    return
                }
                let developStart = CACurrentMediaTime()
                let processed: Data = try autoreleasepool {
                    if isRaw {
                        return try RawDeveloper.develop(data, look: look, scene: scene, intensity: intensity, enhanced: enhanced,
                                                        scale: shot.tuning.scaleFactor)
                    }
                    if format == .crispy {
                        return try RawDeveloper.developProcessed(data, look: look, scene: scene, intensity: intensity, enhanced: enhanced)
                    }
                    return data
                }
                let developed = CACurrentMediaTime() - developStart
                if isRaw || format == .crispy, let thumb = RawDeveloper.thumbnail(processed, fast: true) {
                    DispatchQueue.main.async { self.lastThumbnail = UIImage(cgImage: thumb) }
                }
                let saveStart = CACurrentMediaTime()
                PhotoSaver.save(processed, type: nil, raw: isRaw && keepRAW ? data : nil) { error in
                    let timing = ShotTiming(captured: captured, developed: developed, saved: CACurrentMediaTime() - saveStart)
                    DispatchQueue.main.async {
                        if let error { self.toast = error } else { self.lastTiming = timing }
                    }
                }
            } catch {
                DispatchQueue.main.async { self.toast = "Couldn't develop that photo." }
            }
        }
    }
}

extension CameraController: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        DispatchQueue.main.async {
            self.isRecording = false
            self.recordingStarted = nil
        }
        // A recording stopped by the system (storage, interruption) can still be complete.
        let ok = error == nil || ((error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? false)
        guard ok else {
            try? FileManager.default.removeItem(at: outputFileURL)
            DispatchQueue.main.async { self.toast = "That video didn't save." }
            return
        }
        let thumb = VideoThumbnail.make(outputFileURL)
        DispatchQueue.main.async { if let thumb { self.lastThumbnail = UIImage(cgImage: thumb) } }
        PhotoSaver.saveVideo(outputFileURL) { error in
            try? FileManager.default.removeItem(at: outputFileURL)
            if let error { DispatchQueue.main.async { self.toast = error } }
        }
    }
}

enum VideoThumbnail {
    static func make(_ url: URL) -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        return try? generator.copyCGImage(at: .zero, actualTime: nil)
    }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        frameCounter += 1
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if thumbFromFeed {
            thumbFromFeed = false
            let frame = CIImage(cvPixelBuffer: pixelBuffer)
            let k = 240 / max(frame.extent.width, 1)
            let small = frame.transformed(by: CGAffineTransform(scaleX: k, y: k))
            if let cg = thumbContext.createCGImage(small, from: small.extent) {
                DispatchQueue.main.async { self.lastThumbnail = UIImage(cgImage: cg) }
            }
        }
        if frameCounter % 6 == 0 {
            let bins = Histogram.luma(pixelBuffer, bins: 48)
            DispatchQueue.main.async { self.histogram = bins }
        }
        let peaking = wantsPeaking
        let zebras = zebrasOn
        if frameCounter % 3 == 0 {
            let image = (peaking || zebras) ? FrameOverlay.make(pixelBuffer, peaking: peaking, zebras: zebras) : nil
            DispatchQueue.main.async { if image != nil || self.overlay != nil { self.overlay = image } }
        }
        if smartOn, frameCounter % 12 == 0 { detectScene(pixelBuffer) }
        if frameCounter % 2 == 0, let backdrop = backdropView {
            backdrop.display(LiveLookView.backdrop(CIImage(cvPixelBuffer: pixelBuffer)))
        }
        if liveActive, let live = liveView {
            let frame = CIImage(cvPixelBuffer: pixelBuffer)
            live.display(SceneLook.preview(liveScene, to: frame, intensity: liveIntensity, enhanced: liveEnhanced))
        }
    }

    /// Smart mode: reads light level, sky color and Vision labels about three times a second.
    private func detectScene(_ buffer: CVPixelBuffer) {
        guard let device, let top = SceneStats.top(buffer) else { return }
        if frameCounter % 36 == 0, !labeling {
            labeling = true
            labelQueue.async {
                let request = VNClassifyImageRequest()
                let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:])
                try? handler.perform([request])
                let labels = (request.results ?? []).prefix(40).map { ($0.identifier, $0.confidence) }
                let scores = SceneLabels.scores(labels)
                self.videoQueue.async {
                    self.labelScores = scores
                    self.labeling = false
                }
            }
        }
        let signals = SceneSignals(
            sceneEV: SceneSignals.ev(aperture: Double(device.lensAperture), seconds: device.exposureDuration.seconds,
                                     iso: Double(device.iso)),
            topBrightness: top.brightness, topBlue: top.blue, topWarm: top.warm, topTexture: top.texture,
            hour: Calendar.current.component(.hour, from: Date()),
            skyLabel: labelScores.sky, sunsetLabel: labelScores.sunset, nightLabel: labelScores.night)
        let (raw, confidence) = SceneClassifier.classify(signals)
        let steady = stabilizer.update(raw, confidence: confidence)
        DispatchQueue.main.async { if self.scene != steady, self.settings.smart { self.scene = steady } }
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

/// Focus peaking (sharp edges glow) and zebras (blown highlights striped), from the live Y plane.
enum FrameOverlay {
    static let step = 3

    static func make(_ buffer: CVPixelBuffer, peaking: Bool, zebras: Bool) -> CGImage? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) > 0, let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let luma = UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: rowBytes * height)
        return render(luma: luma, width: width, height: height, rowBytes: rowBytes, peaking: peaking, zebras: zebras)
    }

    /// Marks for one frame. Output is 1/step the size of the input, premultiplied RGBA.
    static func marks(luma: UnsafeBufferPointer<UInt8>, width: Int, height: Int, rowBytes: Int,
                      peaking: Bool, zebras: Bool, threshold: Int = 34) -> (pixels: [UInt8], width: Int, height: Int) {
        let w = max(1, (width - 1) / step), h = max(1, (height - 1) / step)
        var out = [UInt8](repeating: 0, count: w * h * 4)
        guard width > 1, height > 1 else { return (out, w, h) }
        for oy in 0..<h {
            let y = oy * step
            let row = y * rowBytes
            for ox in 0..<w {
                let x = ox * step
                let v = Int(luma[row + x])
                let o = (oy * w + ox) * 4
                if zebras, v >= 248, ((ox + oy) / 2) % 3 == 0 {
                    out[o] = 255; out[o + 1] = 255; out[o + 2] = 255; out[o + 3] = 255
                    continue
                }
                guard peaking else { continue }
                let right = Int(luma[row + x + 1]), below = Int(luma[row + rowBytes + x])
                let edge = abs(right - v) + abs(below - v)
                if edge >= threshold {
                    // Accent orange, stronger on harder edges.
                    let a = min(255, 120 + (edge - threshold) * 4)
                    out[o] = UInt8(255 * a / 255); out[o + 1] = UInt8(122 * a / 255); out[o + 2] = UInt8(26 * a / 255)
                    out[o + 3] = UInt8(a)
                }
            }
        }
        return (out, w, h)
    }

    static func render(luma: UnsafeBufferPointer<UInt8>, width: Int, height: Int, rowBytes: Int,
                       peaking: Bool, zebras: Bool) -> CGImage? {
        let m = marks(luma: luma, width: width, height: height, rowBytes: rowBytes, peaking: peaking, zebras: zebras)
        let data = Data(m.pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: m.width, height: m.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: m.width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
