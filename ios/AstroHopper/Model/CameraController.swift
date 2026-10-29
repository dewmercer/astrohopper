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
    /// The camera sets its own exposure; otherwise `sensitivity` does.
    var autoExposure: Bool {
        didSet {
            UserDefaults.standard.set(autoExposure, forKey: "camera_auto")
            applyExposure()
        }
    }
    /// 0 to 1: longer exposures and higher ISO, then digital gain at the top.
    var sensitivity: Double {
        didSet {
            UserDefaults.standard.set(sensitivity, forKey: "camera_sensitivity")
            applyExposure()
        }
    }
    /// Shows the image in red only, for night mode.
    var nightTint = false { didSet { pipeline.setNight(nightTint) } }

    /// Where the frames are drawn.
    @ObservationIgnored let layer = CALayer()
    @ObservationIgnored private let pipeline = CameraPipeline()

    init() {
        let d = UserDefaults.standard
        autoExposure = d.object(forKey: "camera_auto") as? Bool ?? true
        sensitivity = d.object(forKey: "camera_sensitivity") as? Double ?? 0.7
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
        let exposure = (autoExposure, sensitivity)
        let night = nightTint, zoom = zoom
        pipeline.start(auto: exposure.0, sensitivity: exposure.1, night: night, zoom: zoom) { [weak self] info in
            Task { @MainActor in
                guard let self, self.status == .starting else { return }
                guard let info else {
                    self.status = .unavailable
                    return
                }
                self.fieldOfView = info.fieldOfView
                self.aspect = info.aspect
                self.maxZoom = info.maxZoom
                self.status = .running
            }
        }
    }

    private func applyExposure() {
        pipeline.setExposure(auto: autoExposure, sensitivity: sensitivity)
    }

    // MARK: Exposure

    struct ExposureRange: Sendable {
        var minISO, maxISO: Double
        /// Seconds.
        var minDuration, maxDuration: Double
    }

    /// The longest exposure used, so the image still updates twice a second.
    nonisolated static let longestExposure = 0.5
    /// Digital gain available above the camera's own maximum, in stops.
    nonisolated static let digitalStops = 2.0

    /// Exposure time (seconds), ISO and extra digital gain (stops) for a
    /// sensitivity from 0 to 1. Sensitivity rises evenly in stops: first
    /// longer exposures, then higher ISO, then digital gain.
    nonisolated static func exposure(for sensitivity: Double, range r: ExposureRange)
        -> (duration: Double, iso: Double, digitalGain: Double) {
        let longest = min(r.maxDuration, longestExposure)
        let shortest = max(r.minDuration, 1.0 / 60)
        let low = log2(r.minISO * shortest), high = log2(r.maxISO * longest)
        let stops = low + min(max(sensitivity, 0), 1) * (high + digitalStops - low)
        let camera = min(stops, high)
        let product = pow(2, camera)
        let duration = min(max(product / r.minISO, shortest), longest)
        let iso = min(max(product / duration, r.minISO), r.maxISO)
        return (duration, iso, stops - camera)
    }
}

/// A frame ready to draw. CGImage is immutable, so it is safe to hand over.
struct CameraFrame: @unchecked Sendable {
    let image: CGImage
}

/// Runs the capture session on its own queue and turns frames into images,
/// applying the night tint and digital gain.
private final class CameraPipeline: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    struct Info: Sendable {
        var fieldOfView, aspect, maxZoom: Double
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
    private var digitalGain = 0.0
    private var aspect = 9.0 / 16

    func start(auto: Bool, sensitivity: Double, night: Bool, zoom: Double,
               completion: @escaping @Sendable (Info?) -> Void) {
        queue.async { [self] in
            self.night = night
            if !configured { configured = configure() }
            guard configured, let device else {
                completion(nil)
                return
            }
            applyExposure(auto: auto, sensitivity: sensitivity)
            applyZoom(zoom)
            session.startRunning()
            let maxZoom = min(Double(device.maxAvailableVideoZoomFactor), 10)
            completion(Info(fieldOfView: Double(device.activeFormat.videoFieldOfView), aspect: aspect, maxZoom: maxZoom))
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    func setZoom(_ zoom: Double) { queue.async { [self] in applyZoom(zoom) } }

    func setExposure(auto: Bool, sensitivity: Double) {
        queue.async { [self] in applyExposure(auto: auto, sensitivity: sensitivity) }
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

    private func applyExposure(auto: Bool, sensitivity: Double) {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let format = device.activeFormat
        if auto || !device.isExposureModeSupported(.custom) {
            digitalGain = 0
            device.activeVideoMaxFrameDuration = .invalid  // back to the format's default
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            return
        }
        let range = CameraController.ExposureRange(
            minISO: Double(format.minISO), maxISO: Double(format.maxISO),
            minDuration: format.minExposureDuration.seconds, maxDuration: format.maxExposureDuration.seconds)
        let e = CameraController.exposure(for: sensitivity, range: range)
        digitalGain = e.digitalGain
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
        if digitalGain > 0 {
            image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: digitalGain])
        }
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
