import AVFoundation
import CoreImage
import Observation
import QuartzCore

/// The back camera, shown behind the map in camera view. Frames are only
/// drawn on screen; they are never stored or sent anywhere.
@MainActor
@Observable
final class CameraController {
    enum Status: Equatable { case off, starting, running, denied, unavailable }

    private(set) var status: Status = .off
    /// Field of view across the image's long side, degrees.
    private(set) var fieldOfView: Double = 65
    /// The image's short side over its long side.
    private(set) var aspect: Double = 9.0 / 16
    private(set) var maxZoom: Double = 1
    var zoom: Double = 1 {
        didSet {
            // assigning again runs didSet again (with @Observable), now in range
            guard (1...max(maxZoom, 1)).contains(zoom) else {
                zoom = min(max(zoom, 1), max(maxZoom, 1))
                return
            }
            pipeline.setZoom(zoom)
        }
    }
    /// The camera sets its own exposure; otherwise `exposureTime` and `iso` do.
    var autoExposure: Bool {
        didSet {
            UserDefaults.standard.set(autoExposure, forKey: "camera_auto")
            applyExposure()
        }
    }
    /// Manual exposure time, seconds. The camera uses the nearest it supports.
    var exposureTime: Double {
        didSet {
            UserDefaults.standard.set(exposureTime, forKey: "camera_exposure")
            applyExposure()
        }
    }
    /// Manual ISO. The camera uses the nearest it supports.
    var iso: Double {
        didSet {
            UserDefaults.standard.set(iso, forKey: "camera_iso")
            applyExposure()
        }
    }
    /// What the camera supports, once it has started.
    private(set) var exposureRange: ExposureRange?
    /// Shows the image in red only, for night mode.
    var nightTint = false { didSet { pipeline.setNight(nightTint) } }

    /// Where the frames are drawn.
    @ObservationIgnored let layer = CALayer()
    @ObservationIgnored private let pipeline = CameraPipeline()

    init() {
        let d = UserDefaults.standard
        autoExposure = d.object(forKey: "camera_auto") as? Bool ?? true
        exposureTime = d.object(forKey: "camera_exposure") as? Double ?? 0.25
        iso = d.object(forKey: "camera_iso") as? Double ?? 1600
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        pipeline.onFrame = { [weak self] frame in
            Task { @MainActor in self?.show(frame) }
        }
    }

    private func show(_ frame: CameraFrame) {
        guard status == .running else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = frame.image
        CATransaction.commit()
    }

    func start() {
        guard status == .off else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            run()
        case .notDetermined:
            status = .starting
            Task {
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                status = .off
                if granted { run() } else { status = .denied }
            }
        default:
            status = .denied
        }
    }

    func stop() {
        pipeline.stop()
        if status == .running || status == .starting { status = .off }
        layer.contents = nil
    }

    private func run() {
        status = .starting
        let manual = autoExposure ? nil : ManualExposure(duration: exposureTime, iso: iso)
        let night = nightTint, zoom = zoom
        pipeline.start(manual: manual, night: night, zoom: zoom) { [weak self] info in
            Task { @MainActor in
                guard let self, self.status == .starting else { return }
                guard let info else {
                    self.status = .unavailable
                    return
                }
                self.fieldOfView = info.fieldOfView
                self.aspect = info.aspect
                self.maxZoom = info.maxZoom
                self.exposureRange = info.exposureRange
                self.status = .running
            }
        }
    }

    private func applyExposure() {
        pipeline.setExposure(autoExposure ? nil : ManualExposure(duration: exposureTime, iso: iso))
    }

    // MARK: Exposure

    struct ExposureRange: Sendable, Equatable {
        var minISO, maxISO: Double
        /// Seconds.
        var minDuration, maxDuration: Double
    }

    struct ManualExposure: Sendable, Equatable {
        /// Seconds.
        var duration, iso: Double

        /// The nearest exposure the camera supports.
        func clamped(to r: ExposureRange) -> ManualExposure {
            ManualExposure(duration: min(max(duration, r.minDuration), r.maxDuration),
                           iso: min(max(iso, r.minISO), r.maxISO))
        }
    }

    /// Exposure times offered, seconds. Longer exposures update the image
    /// more slowly.
    nonisolated static let exposureTimes: [Double] = [1.0 / 60, 1.0 / 30, 1.0 / 15, 1.0 / 8, 1.0 / 4, 1.0 / 2, 1]
    /// ISO values offered.
    nonisolated static let isoValues: [Double] = [25, 50, 100, 200, 400, 800, 1600, 3200, 6400, 12800]

    /// The values from `all` that lie within `low...high`, plus the limits
    /// themselves when they aren't already offered, so the camera's own
    /// extremes can be chosen.
    nonisolated static func choices(_ all: [Double], low: Double, high: Double) -> [Double] {
        let close = { (a: Double, b: Double) in abs(a - b) <= 0.02 * max(a, b) }
        var result = all.filter { $0 >= low && $0 <= high }
        if let first = result.first, !close(first, low) { result.insert(low, at: 0) }
        if let last = result.last, !close(last, high) { result.append(high) }
        return result.isEmpty ? [low] : result
    }

    /// The manual exposure the camera actually uses, within its range.
    var effectiveExposure: ManualExposure {
        let m = ManualExposure(duration: exposureTime, iso: iso)
        return exposureRange.map(m.clamped) ?? m
    }

    /// The choice closest to `value`, in stops.
    nonisolated static func nearest(_ value: Double, in choices: [Double]) -> Double {
        choices.min { abs(log2($0 / value)) < abs(log2($1 / value)) } ?? value
    }

    /// Exposure times to choose from: all of them until the camera reports
    /// its range.
    var exposureTimeChoices: [Double] {
        guard let r = exposureRange else { return Self.exposureTimes }
        return Self.choices(Self.exposureTimes, low: max(r.minDuration, Self.exposureTimes[0]), high: r.maxDuration)
    }

    var isoChoices: [Double] {
        guard let r = exposureRange else { return Self.isoValues }
        return Self.choices(Self.isoValues, low: r.minISO, high: r.maxISO)
    }

    /// The next choice above (`step` 1) or below (−1) `value`, or `value`
    /// clamped into the choices when there is none.
    nonisolated static func step(_ value: Double, by step: Int, in choices: [Double]) -> Double {
        guard let first = choices.first, let last = choices.last else { return value }
        if step > 0 { return choices.first { $0 > value * 1.001 } ?? last }
        return choices.last { $0 < value * 0.999 } ?? first
    }

    /// "1/4 s", "1 s".
    nonisolated static func formatExposure(_ seconds: Double) -> String {
        if seconds >= 0.95 { return "\(seconds.formatted(.number.precision(.fractionLength(0...1)))) s" }
        return "1/\(Int((1 / seconds).rounded())) s"
    }

    nonisolated static func formatISO(_ iso: Double) -> String { "ISO \(Int(iso.rounded()))" }
}

/// A frame ready to draw. CGImage is immutable, so it is safe to hand over.
struct CameraFrame: @unchecked Sendable {
    let image: CGImage
}

/// Runs the capture session on its own queue and turns frames into images,
/// applying the night tint.
private final class CameraPipeline: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    struct Info: Sendable {
        var fieldOfView, aspect, maxZoom: Double
        var exposureRange: CameraController.ExposureRange
    }

    /// Set once, before the first `start`.
    var onFrame: (@Sendable (CameraFrame) -> Void)?

    private let queue = DispatchQueue(label: "org.davemercer.AstroHopper.camera")
    // everything below is used only on `queue`
    private let session = AVCaptureSession()
    private var device: AVCaptureDevice?
    private var configured = false
    private let context = CIContext()
    private var night = false
    private var aspect = 9.0 / 16

    func start(manual: CameraController.ManualExposure?, night: Bool, zoom: Double,
               completion: @escaping @Sendable (Info?) -> Void) {
        queue.async { [self] in
            self.night = night
            if !configured { configured = configure() }
            guard configured, let device else {
                completion(nil)
                return
            }
            applyExposure(manual)
            applyZoom(zoom)
            session.startRunning()
            let maxZoom = min(Double(device.maxAvailableVideoZoomFactor), 10)
            completion(Info(fieldOfView: Double(device.activeFormat.videoFieldOfView), aspect: aspect, maxZoom: maxZoom,
                            exposureRange: Self.range(of: device.activeFormat)))
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    func setZoom(_ zoom: Double) { queue.async { [self] in applyZoom(zoom) } }

    func setExposure(_ manual: CameraController.ManualExposure?) {
        queue.async { [self] in applyExposure(manual) }
    }

    private static func range(of format: AVCaptureDevice.Format) -> CameraController.ExposureRange {
        CameraController.ExposureRange(
            minISO: Double(format.minISO), maxISO: Double(format.maxISO),
            minDuration: format.minExposureDuration.seconds, maxDuration: format.maxExposureDuration.seconds)
    }

    func setNight(_ on: Bool) { queue.async { [self] in night = on } }

    private func configure() -> Bool {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else { return false }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        guard session.canAddInput(input) else { return false }
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { return false }
        session.addOutput(output)
        if let connection = output.connection(with: .video) {
            // the app is portrait only
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
            // stabilization crops and shifts the image, which would move it off the map
            if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
        }
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        if dims.width > 0, dims.height > 0 {
            aspect = Double(min(dims.width, dims.height)) / Double(max(dims.width, dims.height))
        }
        if (try? device.lockForConfiguration()) != nil {
            // the sky is at infinity, and autofocus can't find stars
            if device.isLockingFocusWithCustomLensPositionSupported, device.isFocusModeSupported(.locked) {
                device.setFocusModeLocked(lensPosition: 1.0)
            }
            device.unlockForConfiguration()
        }
        self.device = device
        return true
    }

    private func applyZoom(_ zoom: Double) {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        let z = min(max(zoom, 1), Double(device.maxAvailableVideoZoomFactor))
        device.videoZoomFactor = CGFloat(z)
        device.unlockForConfiguration()
    }

    private func applyExposure(_ manual: CameraController.ManualExposure?) {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let format = device.activeFormat
        guard let manual, device.isExposureModeSupported(.custom) else {
            device.activeVideoMaxFrameDuration = .invalid  // back to the format's default
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            return
        }
        let e = manual.clamped(to: Self.range(of: format))
        let duration = CMTime(seconds: e.duration, preferredTimescale: 1_000_000)
        // let frames last as long as the exposure
        if let rates = format.videoSupportedFrameRateRanges.first {
            device.activeVideoMaxFrameDuration = CMTimeClampToRange(
                max(duration, device.activeVideoMinFrameDuration),
                range: CMTimeRange(start: rates.minFrameDuration, end: rates.maxFrameDuration))
        }
        device.setExposureModeCustom(duration: duration, iso: Float(e.iso))
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        // late frames are dropped by the output, so the queue never backs up
        guard let onFrame, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var image = CIImage(cvPixelBuffer: buffer)
        if night {
            // brightness into the red channel only
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.3, y: 0.59, z: 0.11, w: 0),
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        }
        guard let cg = context.createCGImage(image, from: image.extent) else { return }
        onFrame(CameraFrame(image: cg))
    }
}
