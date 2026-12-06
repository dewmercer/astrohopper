import Foundation
import Network
import Observation
import SwiftUI

enum WikiMode: String, CaseIterable, Identifiable {
    case never = "no", dayOnly = "day", always = "always"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .never: "Never"
        case .dayOnly: "Day Only"
        case .always: "Always"
        }
    }
}

/// Screen positions of selectable objects from the last rendered frame.
/// Written by the renderer, read by tap handling; deliberately not observed.
final class HitTargets {
    var items: [(x: Double, y: Double, index: Int)] = []

    func nearest(x: Double, y: Double) -> Int? {
        var best: Int?
        var bestDist = Double.greatestFiniteMagnitude
        for it in items {
            let d = (it.x - x) * (it.x - x) + (it.y - y) * (it.y - y)
            if d < bestDist {
                bestDist = d
                best = it.index
            }
        }
        return best
    }
}

@MainActor
@Observable
final class AppModel {
    static let fovValues: [Double] = [7, 15, 30, 60, 90, 120, 150]

    let motion = MotionTracker()
    let telescope = TelescopeController()
    let location = LocationProvider()
    let log: ObservingLog
    let camera = CameraController()
    private(set) var catalog: Catalog
    @ObservationIgnored private let planets: Planets?
    @ObservationIgnored let hitTargets = HitTargets()
    @ObservationIgnored private let defaults = UserDefaults.standard
    /// Reads the device's connection state; it does not contact any server.
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    private(set) var isOnline = false

    // MARK: Settings (persisted under the web app's localStorage key names)

    var fov: Double = 60
    var starMag: Int { didSet { defaults.set(starMag, forKey: "mag_mag_val") } }
    var dsoMag: Int { didSet { defaults.set(dsoMag, forKey: "mag_dso_level_val") } }
    var fontBoost: Int { didSet { defaults.set(fontBoost, forKey: "user_fs") } }
    var nightMode: Bool { didSet { save(nightMode, "NM_checked") } }
    /// The moon button: day mode to night mode, and back unless night mode
    /// is locked.
    func toggleNight() {
        if !nightMode {
            nightMode = true
        } else if !nightVisionLock {
            nightMode = false
        }
    }

    /// While night mode is on, keeps it on (the moon button can't turn it
    /// off) with the screen at minimum brightness.
    var nightVisionLock: Bool { didSet { defaults.set(nightVisionLock, forKey: "night_lock") } }

    /// Night mode is on and locked.
    var nightLocked: Bool { nightMode && nightVisionLock }
    var alignOnDSO: Bool { didSet { save(alignOnDSO, "align_dso_checked") } }
    var showStarNames: Bool { didSet { save(showStarNames, "show_star_names_checked") } }
    var pinchZoom: Bool { didSet { save(pinchZoom, "pinch_zoom") } }
    var showTutorial: Bool { didSet { defaults.set(showTutorial ? "0" : "1", forKey: "qs_hide_v2") } }
    var wikiMode: WikiMode { didSet { defaults.set(wikiMode.rawValue, forKey: "opt_wiki_info_opt") } }
    var shown: [ObjectType: Bool] { didSet { for (t, v) in shown { save(v, "\(t.rawValue)_checked") } } }
    /// Altitude limits in degrees, nil for none. Objects outside them can't
    /// be selected, and a connected telescope never points outside them.
    var minAltitude: Double? {
        didSet {
            defaults.set(minAltitude, forKey: "alt_min")
            telescope.minAltitude = max(minAltitude ?? 0, 0)
        }
    }
    var maxAltitude: Double? {
        didSet {
            defaults.set(maxAltitude, forKey: "alt_max")
            telescope.maxAltitude = maxAltitude
        }
    }

    /// Angle between the phone's top edge and the telescope, in degrees,
    /// toward the back of the phone: 0 with the top edge along the tube, 90
    /// with the back of the phone facing where the telescope points; never
    /// outside that range. Changing it clears the alignment, which was made
    /// for the old angle.
    var phoneAngle: Double {
        didSet {
            // assigning again runs didSet again (with @Observable), now in range
            guard (0...90).contains(phoneAngle) else {
                phoneAngle = min(max(phoneAngle, 0), 90)
                return
            }
            defaults.set(phoneAngle, forKey: "phone_angle")
            if phoneAngle != oldValue {
                if waitingForAlign { cancelAlign() }
                clearPhoneAlignment()
            }
        }
    }

    /// The telescope's direction in the phone's coordinates (x right, y
    /// toward the top edge, z out of the screen), before alignment: set by
    /// the phone angle, or out of the back in camera view.
    var pointingAxis: Vec3 {
        if cameraView { return Vec3(0, 0, -1) }
        let a = phoneAngle * deg2rad
        return Vec3(0, cos(a), -sin(a))
    }

    /// Stars per alignment: 1 is the web app's single-star alignment.
    var alignStarsRequired: Int { didSet { defaults.set(alignStarsRequired, forKey: "align_stars") } }
    var finderCircle: Bool { didSet { defaults.set(finderCircle, forKey: "finder_circle") } }
    /// Finder's true field of view, degrees.
    var finderFOV: Double { didSet { defaults.set(finderFOV, forKey: "finder_fov") } }
    var eyepieceCircle: Bool { didSet { defaults.set(eyepieceCircle, forKey: "eyepiece_circle") } }
    var scopeFocalLength: Double { didSet { defaults.set(scopeFocalLength, forKey: "scope_fl") } }
    var eyepieceFocalLength: Double { didSet { defaults.set(eyepieceFocalLength, forKey: "eyepiece_fl") } }
    /// Eyepiece apparent field of view, degrees.
    var eyepieceAFOV: Double { didSet { defaults.set(eyepieceAFOV, forKey: "eyepiece_afov") } }

    /// Eyepiece true field of view in degrees (apparent field ÷ magnification).
    var eyepieceFOV: Double? {
        guard scopeFocalLength > 0, eyepieceFocalLength > 0, eyepieceAFOV > 0 else { return nil }
        return eyepieceAFOV * eyepieceFocalLength / scopeFocalLength
    }

    /// Diameters in degrees of the circles drawn around the view center.
    var fieldCircles: (finder: Double?, eyepiece: Double?) {
        (finderCircle && finderFOV > 0 ? finderFOV : nil, eyepieceCircle ? eyepieceFOV : nil)
    }

    // MARK: Camera view

    /// The camera image is shown behind the map, and the camera's axis
    /// (out of the back of the phone) is where the telescope points.
    var cameraView: Bool {
        didSet {
            guard cameraView != oldValue else { return }
            defaults.set(cameraView, forKey: "camera_view")
            // an alignment in progress used the other axis
            if waitingForAlign {
                if alignSamples.isEmpty { cancelAlign() } else { finishAlign() }
            }
            if cameraView { camera.start() } else { camera.stop() }
        }
    }

    /// The map's projection for a view of this size: the camera's own in
    /// camera view, so stars line up with the image.
    func projection(width: Double, height: Double) -> Projection {
        guard cameraView else { return Projection(fovDegrees: fov, width: width, height: height) }
        return Projection(cameraFieldOfView: camera.fieldOfView, aspect: camera.aspect, zoom: camera.zoom,
                          width: width, height: height)
    }

    // MARK: Pointing state

    /// `align`: waiting for the user to tap the alignment star; `confirm`:
    /// waiting for them to say the telescope is centered on it.
    enum SelectMode { case target, align, confirm }

    private(set) var selectMode: SelectMode = .target
    private(set) var targetIndex: Int?
    private(set) var alignIndex: Int?
    /// `global_use_gyro`: aligned on a star and tracking with the gyroscope.
    private(set) var aligned = false
    private(set) var useCompass = false
    private(set) var compassAvailable = false
    private var alignment = PointingModel()
    /// Whether the alignment was made in camera view, along the camera's axis.
    private(set) var alignedWithCamera = false
    /// Stars used in the current alignment, in order.
    private(set) var alignSamples: [AlignmentSample] = []
    /// RMS mismatch of a multi-star alignment, degrees.
    private(set) var alignmentError: Double?
    /// The star suggested for the next step of a multi-star alignment.
    private(set) var suggestedAlignIndex: Int?
    @ObservationIgnored private var skippedSuggestions: Set<Int> = []
    /// Whether the target (or suggested star) is inside the finder or
    /// eyepiece circle; with some slack before it counts as having left.
    private(set) var guideInFinder = false
    private(set) var guideInEyepiece = false
    private var alphaUserOffset = 0.0
    private var alphaDiff = 0.0
    @ObservationIgnored private var pressStart: TimeInterval?
    /// Alignment in effect before `align()`, restored by `cancelAlign()`.
    @ObservationIgnored private var previousAlignment: (aligned: Bool, model: PointingModel, samples: [AlignmentSample],
                                                        error: Double?, alphaDiff: Double, offset: Double, index: Int?,
                                                        camera: Bool)?
    @ObservationIgnored private var planetsComputedAt: (date: Date, lat: Double, lon: Double)?

    // MARK: Watch lists and user objects

    private(set) var watchListText: String
    private(set) var watchList = WatchList()
    private(set) var currentList = -1
    private var currentItem = -1
    private var currentItemTarget: Int?
    private(set) var userObjectsText: String

    var loadError: String?

    init(log: ObservingLog = ObservingLog()) {
        self.log = log
        let d = UserDefaults.standard
        func flag(_ key: String, _ def: Bool) -> Bool {
            (d.string(forKey: "opt_" + key)).map { $0 == "1" } ?? def
        }
        starMag = d.object(forKey: "mag_mag_val") as? Int ?? 4
        dsoMag = d.object(forKey: "mag_dso_level_val") as? Int ?? 5
        fontBoost = d.object(forKey: "user_fs") as? Int ?? 0
        nightMode = flag("NM_checked", false)
        nightVisionLock = d.bool(forKey: "night_lock")
        alignOnDSO = flag("align_dso_checked", false)
        showStarNames = flag("show_star_names_checked", true)
        pinchZoom = flag("pinch_zoom", true)
        showTutorial = d.string(forKey: "qs_hide_v2") != "1"
        wikiMode = WikiMode(rawValue: d.string(forKey: "opt_wiki_info_opt") ?? "") ?? .dayOnly
        alignStarsRequired = min(3, max(1, d.object(forKey: "align_stars") as? Int ?? 1))
        phoneAngle = min(max(d.object(forKey: "phone_angle") as? Double ?? 0, 0), 90)
        cameraView = d.bool(forKey: "camera_view")
        // limits set on the telescope screen before they became general settings
        let oldMax = d.object(forKey: "scope_max_alt") as? Double
        minAltitude = d.object(forKey: "alt_min") as? Double ?? d.object(forKey: "scope_min_alt") as? Double
        maxAltitude = d.object(forKey: "alt_max") as? Double ?? oldMax.flatMap { $0 < 90 ? $0 : nil }
        finderCircle = d.object(forKey: "finder_circle") as? Bool ?? false
        finderFOV = d.object(forKey: "finder_fov") as? Double ?? 6
        eyepieceCircle = d.object(forKey: "eyepiece_circle") as? Bool ?? false
        scopeFocalLength = d.object(forKey: "scope_fl") as? Double ?? 1200
        eyepieceFocalLength = d.object(forKey: "eyepiece_fl") as? Double ?? 25
        eyepieceAFOV = d.object(forKey: "eyepiece_afov") as? Double ?? 52
        var shown: [ObjectType: Bool] = [:]
        for t in ObjectType.allCases where t != .star {
            shown[t] = flag("\(t.rawValue)_checked", true)
        }
        shown[.star] = true
        self.shown = shown
        watchListText = d.string(forKey: "watch_list") ?? ""
        userObjectsText = d.string(forKey: "user_dso") ?? ""

        do {
            catalog = try Catalog.loadBundled()
        } catch {
            catalog = try! Catalog(json: Data(#"{"objects":[],"typeEnd":{},"lines":[]}"#.utf8))
            loadError = "Could not load the star catalog: \(error.localizedDescription)"
        }
        planets = (try? VSOP87.loadBundled()).map(Planets.init)

        let user = UserObjects.parse(userObjectsText, existing: catalog.baseNames).0
        catalog.setUserObjects(user)
        watchList = WatchList.parse(watchListText) { [catalog] in catalog.contains(normalizedName: $0) }.0
        telescope.fallbackAltitude = { [weak self] in self?.cameraRays().altAz.alt }
        telescope.minAltitude = max(minAltitude ?? 0, 0)
        telescope.maxAltitude = maxAltitude
    }

    private func save(_ v: Bool, _ key: String) {
        defaults.set(v ? "1" : "0", forKey: "opt_" + key)
    }

    // MARK: Startup

    func start() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated { self?.isOnline = path.status == .satisfied }
        }
        pathMonitor.start(queue: .main)
        location.start()
        motion.start(trueNorth: location.authorized)
        compassAvailable = motion.hasCompass
        if compassAvailable { compassMode() } else { noCompass() }
        setAligned(false)
        updatePlanets(force: true)
    }

    /// Called periodically: switches to the true-north frame once location is
    /// authorized and refreshes planet positions.
    func tick() {
        motion.start(trueNorth: location.authorized)
        if motion.hasCompass != compassAvailable {
            compassAvailable = motion.hasCompass
            if !compassAvailable { noCompass() }
        }
        updatePlanets(force: false)
    }

    private func updatePlanets(force: Bool) {
        guard let planets else { return }
        let now = Date()
        let lat = location.latitude, lon = location.longitude
        if !force, let last = planetsComputedAt,
           now.timeIntervalSince(last.date) < 30, last.lat == lat, last.lon == lon {
            return
        }
        planetsComputedAt = (now, lat, lon)
        let jd = Sky.julianDay(now)
        for i in catalog.planetIndices {
            guard let name = catalog[i].name else { continue }
            let p = planets.raDec(of: name, julianDayUTC: jd, lat: lat, lon: lon)
            catalog.movePlanet(at: i, ra: p.ra, de: p.de)
        }
    }

    // MARK: Pointing model

    /// `gdata.alpha`: the compass in compass mode, fixed at 0 in manual mode.
    private var baseAlpha: Double { useCompass ? (motion.compassAlpha ?? 0) : 0 }

    var currentAlpha: Double {
        aligned ? motion.gyroAlpha + alphaDiff : baseAlpha + alphaUserOffset
    }

    func cameraRays() -> CameraRays {
        rays(measuredAttitude, alignment: aligned ? currentAlignment : nil)
    }

    /// Rays for an attitude; without an alignment, along the nominal axis.
    private func rays(_ attitude: Mat3, alignment: PointingModel?) -> CameraRays {
        let a = alignment ?? PointingModel(tubeAxis: pointingAxis)
        return cameraView ? CameraRays(cameraAttitude: attitude, alignment: a)
                          : CameraRays(deviceToENU: attitude, alignment: a)
    }

    /// The alignment for the current axis. One made along the other axis
    /// still corrects the sensors, but not how that axis sits on the tube.
    private var currentAlignment: PointingModel {
        alignedWithCamera == cameraView ? alignment : PointingModel(world: alignment.world, tubeAxis: pointingAxis)
    }

    /// Device-to-ENU attitude from the sensors, before alignment corrections.
    private var measuredAttitude: Mat3 {
        Mat3.rotZ(degrees: currentAlpha) * motion.tilt
    }

    func equatorialToENU(_ date: Date) -> Mat3 {
        Sky.equatorialToENU(date: date, latDegrees: location.latitude, lonDegrees: location.longitude)
    }

    /// Where an object appears (east-north-up), with refraction: where the
    /// telescope has to point to see it.
    func skyENU(_ obj: SkyObject, _ date: Date) -> Vec3 {
        Refraction.apparent(equatorialToENU(date) * obj.eq)
    }

    func skyENU(_ index: Int, _ date: Date) -> Vec3 { skyENU(catalog[index], date) }

    private func setAligned(_ value: Bool) {
        aligned = value
    }

    /// Altitude/azimuth of the view and, with a target, how far to move:
    /// positive `up` means move up, positive `right` means move right (degrees).
    func pointing(at date: Date) -> (alt: Double, az: Double, up: Double?, right: Double?) {
        let cam = cameraRays()
        let (alt, az) = cam.altAz
        guard let t = guideObject else { return (alt, az, nil, nil) }
        let ray = skyENU(t, date)
        let x = -dot(cam.left, ray), y = dot(cam.top, ray), z = dot(cam.fwd, ray)
        return (alt, az, atan2(y, z) * rad2deg, atan2(x, z) * rad2deg)
    }

    func compassMode() {
        guard compassAvailable else { return }
        useCompass = true
        alphaUserOffset = 0
    }

    func manualMode() {
        alphaUserOffset = baseAlpha
        useCompass = false
    }

    private func noCompass() {
        useCompass = false
        compassAvailable = false
    }

    /// Port of `align()`.
    func align() {
        if aligned && !useCompass {
            // realign in manual mode: keep bearing
            alphaUserOffset = motion.gyroAlpha + alphaDiff - baseAlpha
        }
        previousAlignment = (aligned, alignment, alignSamples, alignmentError, alphaDiff, alphaUserOffset, alignIndex,
                             alignedWithCamera)
        setAligned(false)
        alignIndex = nil
        alignSamples = []
        alignmentError = nil
        skippedSuggestions = []
        suggestedAlignIndex = nil
        firstStarSuggestion = nil
        selectMode = .align
    }

    /// Between the stars of a multi-star alignment: already aligned on at
    /// least one star and waiting for the next.
    var isAligningNextStar: Bool { selectMode != .target && !alignSamples.isEmpty }

    /// Ends a multi-star alignment with the stars aligned so far.
    func finishAlign() {
        selectMode = .target
        suggestedAlignIndex = nil
        skippedSuggestions = []
        if let last = alignSamples.last { alignIndex = last.index }
    }

    /// Suggests a different star for the next alignment step.
    func suggestAnotherStar() {
        if !isAligningNextStar, let first = firstStarSuggestion, let t = targetIndex {
            skippedSuggestions.insert(first)
            firstStarSuggestion = starNear(t, excluding: skippedSuggestions)
            if firstStarSuggestion == nil {
                skippedSuggestions = []
                firstStarSuggestion = starNear(t)
            }
            return
        }
        if let s = suggestedAlignIndex { skippedSuggestions.insert(s) }
        suggestNextStar()
        if suggestedAlignIndex == nil, !skippedSuggestions.isEmpty {
            skippedSuggestions = []
            suggestNextStar()
        }
    }

    private func suggestNextStar(date: Date = Date()) {
        let toENU = equatorialToENU(date)
        let used = Set(alignSamples.map(\.index))
        var candidates: [(index: Int, enu: Vec3, mag: Double)] = []
        let maxMag = min(Double(starMag), 2.5)
        for i in 0..<catalog.count where !used.contains(i) && !skippedSuggestions.contains(i) {
            let o = catalog[i]
            guard o.name != nil, o.name != "Moon", shown[o.type] == true else { continue }
            guard (o.type == .star && o.mag <= maxMag) || o.type == .planet else { continue }
            let enu = Refraction.apparent(toENU * o.eq)
            // keep a little inside the limits, so the star can be reached and centered
            if let max = maxAltitude, enu.z > sin((max - 2) * deg2rad) { continue }
            if let min = minAltitude, enu.z < sin((min + 2) * deg2rad) { continue }
            candidates.append((i, enu, o.mag))
        }
        suggestedAlignIndex = Alignment.suggest(candidates: candidates, used: alignSamples.map(\.star))
    }

    /// A star near the target to align on first, when re-aligning for
    /// accuracy there (see `realignNearTarget()`).
    private(set) var firstStarSuggestion: Int?

    /// The star suggested for the alignment step in progress, if any.
    var alignSuggestion: Int? {
        if isAligningNextStar { return suggestedAlignIndex }
        return selectMode == .align ? firstStarSuggestion : nil
    }

    /// The suggested alignment star while aligning, otherwise the target.
    var guideObject: SkyObject? {
        if let s = alignSuggestion { return catalog[s] }
        return target
    }

    // MARK: Alignment health

    /// The phone took a hard knock since the last alignment, so it may have
    /// shifted on the tube.
    private(set) var bumpedSinceAlignment = false
    /// The phone and an aligned mount have disagreed for a while, by this
    /// many degrees: the phone has probably moved on the tube.
    private(set) var phoneMountDisagreement: Double?
    @ObservationIgnored private var disagreementSamples = 0

    /// Called when the motion sensors report a jolt.
    func phoneWasBumped() {
        if aligned && selectMode == .target { bumpedSinceAlignment = true }
    }

    func dismissAlignmentWarning() {
        bumpedSinceAlignment = false
        phoneMountDisagreement = nil
        disagreementSamples = -600  // don't warn again for a minute
    }

    /// Degrees from the target to the nearest alignment star.
    func alignmentDistance(to index: Int, date: Date = Date()) -> Double? {
        guard aligned, !alignSamples.isEmpty else { return nil }
        let t = skyENU(index, date)
        // where the telescope pointed for each star, against where it has to
        // point now: what matters is how far the tube has moved
        return alignSamples.map { s in
            acos(max(-1, min(1, dot(s.star, t)))) * rad2deg
        }.min()
    }

    /// Beyond this distance from the alignment stars, accuracy suffers.
    var alignmentReach: Double { alignSamples.count >= 2 ? 90 : 45 }

    /// A warning about the alignment for the card, or nil when it looks good.
    func alignmentWarning(date: Date = Date()) -> String? {
        guard aligned, selectMode == .target else { return nil }
        if alignedWithCamera != cameraView {
            return "Aligned with the camera \(alignedWithCamera ? "on" : "off"). Align again for full accuracy."
        }
        if let d = phoneMountDisagreement {
            return "The phone and the mount disagree by \(d.formatted(.number.precision(.fractionLength(1))))°. The phone may have moved on the tube. Align again."
        }
        if bumpedSinceAlignment {
            return "The phone was bumped. Check that a star is still where the map shows it, or align again."
        }
        if let t = targetIndex, let d = alignmentDistance(to: t, date: date), d > alignmentReach {
            return "\(Int(d))° from the alignment star\(alignSamples.count > 1 ? "s" : ""). Aligning on a star near \(catalog[t].displayName) is more accurate."
        }
        return nil
    }

    /// The bright star nearest a target, well inside the altitude limits.
    func starNear(_ index: Int, date: Date = Date(), excluding: Set<Int> = []) -> Int? {
        let t = skyENU(index, date)
        let maxMag = max(2.5, min(Double(starMag), 3.5))
        var best: (index: Int, distance: Double)?
        for i in 0..<catalog.count where i != index && !excluding.contains(i) {
            let o = catalog[i]
            guard o.type == .star, o.name != nil, o.mag <= maxMag else { continue }
            let enu = skyENU(o, date)
            if enu.z < sin(max(minAltitude ?? 0, 0) * deg2rad + 2 * deg2rad) { continue }
            if let max = maxAltitude, enu.z > sin((max - 2) * deg2rad) { continue }
            let d = acos(max(-1, min(1, dot(enu, t))))
            if best == nil || d < best!.distance { best = (i, d) }
        }
        return best?.index
    }

    /// Starts a new alignment, suggesting a bright star near the target.
    func realignNearTarget() {
        guard let t = targetIndex else { return }
        align()
        firstStarSuggestion = starNear(t)
    }

    /// Compares where the phone and an aligned mount point; called often.
    private func checkPhoneAgainstMount() {
        guard aligned, selectMode == .target, alignedWithCamera == cameraView, let scope = telescope.pointingENU,
              telescope.activity == .idle || telescope.activity == .tracking else {
            disagreementSamples = min(disagreementSamples, 0)
            return
        }
        let d = acos(max(-1, min(1, dot(cameraRays().fwd, scope)))) * rad2deg
        if d > 1.5 {
            disagreementSamples += 1
            // three seconds in a row, so a moving phone doesn't count
            if disagreementSamples >= 30 { phoneMountDisagreement = d }
        } else {
            disagreementSamples = min(disagreementSamples, 0)
            if d < 1 { phoneMountDisagreement = nil }
        }
    }

    /// Leaves alignment mode (or drops the chosen star) and restores the
    /// alignment that was in effect before.
    func cancelAlign() {
        guard selectMode != .target else { return }
        if !alignSamples.isEmpty {
            // multi-star: cancelling a chosen star waits for another one;
            // otherwise keep the stars aligned so far
            if selectMode == .confirm {
                selectMode = .align
                alignIndex = alignSamples.last?.index
            } else {
                finishAlign()
            }
            return
        }
        selectMode = .target
        firstStarSuggestion = nil
        if let p = previousAlignment {
            alignment = p.model
            alignSamples = p.samples
            alignmentError = p.error
            alphaDiff = p.alphaDiff
            alphaUserOffset = p.offset
            alignIndex = p.index
            alignedWithCamera = p.camera
            setAligned(p.aligned)
        }
        previousAlignment = nil
    }

    var alignObject: SkyObject? { alignIndex.map { catalog[$0] } }

    /// Forgets the phone's alignment, keeping the target and the mount's.
    private func clearPhoneAlignment() {
        if aligned && !useCompass {
            // keep the bearing in manual mode, as `align()` does
            alphaUserOffset = motion.gyroAlpha + alphaDiff - baseAlpha
        }
        alignment = PointingModel(tubeAxis: pointingAxis)
        alignSamples = []
        alignmentError = nil
        suggestedAlignIndex = nil
        alignIndex = nil
        previousAlignment = nil
        setAligned(false)
    }

    /// Port of `resetAll()`.
    func resetAll() {
        telescope.resetAlignment()
        alignSamples = []
        alignmentError = nil
        suggestedAlignIndex = nil
        selectMode = .target
        targetIndex = nil
        alignIndex = nil
        setAligned(false)
    }

    func validAlignType(_ t: ObjectType) -> Bool {
        alignOnDSO ? t != .constellation : (t == .star || t == .planet)
    }

    var waitingForAlign: Bool { selectMode != .target }

    /// Tap on the map at a screen point (selectionEvent).
    func tap(x: Double, y: Double) {
        let index = hitTargets.nearest(x: x, y: y)
        // an object outside the altitude limits selects nothing
        if let index, isOutsideLimits(index) {
            switch selectMode {
            case .target: targetIndex = nil
            case .confirm:
                alignIndex = nil
                selectMode = .align
            case .align: break
            }
            return
        }
        switch selectMode {
        case .target:
            selectTarget(index)
        case .align, .confirm:
            // while confirming, tapping another star changes the choice
            if let index { chooseAlignStar(index) }
        }
    }

    /// Replaces `selectAlignWithTimer()`: the chosen star waits for the user
    /// to confirm that the telescope is centered on it.
    func chooseAlignStar(_ index: Int) {
        guard !isOutsideLimits(index) else { return }
        alignIndex = index
        selectMode = .confirm
    }

    /// How long before the finger touches the Aligned button the attitude
    /// is taken, so the touch itself can't move the alignment.
    static let touchLead: TimeInterval = 0.25

    /// Called when a finger lands on the Aligned button.
    func alignButtonPressed() {
        pressStart = ProcessInfo.processInfo.systemUptime
    }

    /// The user says the telescope is centered on the chosen star.
    func confirmAlign() {
        guard selectMode == .confirm, let index = alignIndex else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let t = min(pressStart ?? now, now) - Self.touchLead
        pressStart = nil
        selectAlign(index, date: Date(timeIntervalSinceNow: t - now), reading: motion.reading(at: t))
    }

    /// Port of `selectAlign()`, extended to several stars. The first star
    /// centers the view exactly, like the web app; each further star refits
    /// the pointing model to all of them.
    /// `reading` is the sensor reading to align with (by default the latest).
    func selectAlign(_ index: Int, date: Date = Date(), reading: MotionTracker.Reading? = nil) {
        let star = skyENU(index, date)
        let r = reading ?? motion.current
        let base = useCompass ? (r.compassAlpha ?? 0) : 0
        let attitude = Mat3.rotZ(degrees: aligned ? r.gyroAlpha + alphaDiff : base + alphaUserOffset) * r.tilt
        if alignSamples.isEmpty || !aligned {
            let cam = rays(attitude, alignment: nil)
            alignment = PointingModel(world: Alignment.oneStar(camera: cam, star: star), tubeAxis: pointingAxis)
            alignedWithCamera = cameraView
            alphaDiff = (base + alphaUserOffset) - r.gyroAlpha
            alignSamples = [AlignmentSample(index: index, deviceToENU: attitude, star: star)]
            alignmentError = nil
        } else {
            // the gyroscope frame from the first star is kept, so all samples agree
            alignSamples.append(AlignmentSample(index: index, deviceToENU: attitude, star: star))
            alignment = Alignment.fit(alignSamples, axis: pointingAxis)
            alignmentError = Alignment.rmsError(alignment, alignSamples)
        }
        // each confirmed star also aligns a connected mount
        telescope.addAlignmentStar(index: index, star: star, latitude: location.latitude,
                                   restart: alignSamples.count == 1)
        setAligned(true)
        alignIndex = index
        previousAlignment = nil
        firstStarSuggestion = nil
        bumpedSinceAlignment = false
        phoneMountDisagreement = nil
        disagreementSamples = 0
        if alignSamples.count < alignStarsRequired {
            selectMode = .align
            skippedSuggestions = []
            suggestNextStar(date: date)
        } else {
            finishAlign()
        }
    }

    /// Slews a connected, aligned mount to a catalog object and, if set, tracks it.
    func slew(to index: Int) {
        telescope.goto(name: catalog[index].displayName) { [weak self] date in
            guard let self else { return Vec3(0, 0, 1) }
            return skyENU(index, date)
        }
    }

    /// Called several times a second: tracks whether the target (or the
    /// suggested alignment star) has entered the finder or eyepiece circle.
    func updateProximity(date: Date = Date()) {
        checkPhoneAgainstMount()
        guard aligned, let g = guideObject else {
            guideInFinder = false
            guideInEyepiece = false
            return
        }
        let ray = skyENU(g, date)
        let distance = acos(max(-1, min(1, dot(cameraRays().fwd, ray)))) * rad2deg
        func inside(_ diameter: Double?, _ was: Bool) -> Bool {
            guard let diameter else { return false }
            return distance < diameter / 2 * (was ? 1.15 : 1)
        }
        let circles = fieldCircles
        let finder = inside(circles.finder, guideInFinder)
        let eyepiece = inside(circles.eyepiece, guideInEyepiece)
        if finder != guideInFinder { guideInFinder = finder }
        if eyepiece != guideInEyepiece { guideInEyepiece = eyepiece }
    }

    /// Horizontal drag in manual mode moves the map (`moveSky()`); in demo mode
    /// the drag moves the virtual telescope instead.
    func drag(dx: Double, dy: Double, size: CGSize) {
        let proj = projection(width: size.width, height: size.height)
        let fovLR = proj.fovLR
        let fovTD = asin(proj.limY) * 2 * rad2deg
        if motion.isDemo {
            motion.demoMove(dAlpha: dx / size.width * fovLR, dBeta: dy / size.height * fovTD)
        }
        if !useCompass {
            alphaUserOffset += dx / size.width * fovLR
        }
    }

    // MARK: Field of view

    static let cameraZoomValues: [Double] = [1, 2, 3, 5, 10]

    func zoomOut() {
        if cameraView {
            camera.zoom = Self.cameraZoomValues.last { $0 < camera.zoom - 0.01 } ?? 1
            return
        }
        let v = Self.fovValues
        for i in 0..<(v.count - 1) where fov == v[i] || (v[i] < fov && fov < v[i + 1]) {
            fov = v[i + 1]
            return
        }
    }

    func zoomIn() {
        if cameraView {
            camera.zoom = Self.cameraZoomValues.first { $0 > camera.zoom + 0.01 && $0 <= camera.maxZoom } ?? camera.maxZoom
            return
        }
        let v = Self.fovValues
        for i in stride(from: v.count - 1, to: 0, by: -1) where fov == v[i] || (v[i - 1] < fov && fov < v[i]) {
            fov = v[i - 1]
            return
        }
    }

    /// What a pinch starts from: the field of view, or the camera's zoom.
    var pinchStart: Double { cameraView ? camera.zoom : fov }

    func pinch(startFOV: Double, scale: Double) {
        guard pinchZoom, scale > 0 else { return }
        if cameraView {
            camera.zoom = startFOV * scale
            return
        }
        let f = 2 * atan(tan(startFOV * deg2rad / 2) / scale) * rad2deg
        fov = max(Self.fovValues.first!, min(Self.fovValues.last!, f.rounded()))
    }

    // MARK: Targets

    var target: SkyObject? { targetIndex.map { catalog[$0] } }

    func selectTarget(_ index: Int?) {
        if let index, isOutsideLimits(index) { return }
        targetIndex = index
    }

    /// Why an object can't be selected right now, or nil if it can: objects
    /// outside the altitude limits can't be targets or alignment stars.
    func limitNote(_ index: Int, date: Date = Date()) -> String? {
        let z = skyENU(index, date).z
        if let max = maxAltitude, z > sin(max * deg2rad) { return "Above the \(Int(max))° maximum altitude" }
        if let min = minAltitude, z < sin(min * deg2rad) { return "Below the \(Int(min))° minimum altitude" }
        return nil
    }

    func isOutsideLimits(_ index: Int, date: Date = Date()) -> Bool {
        limitNote(index, date: date) != nil
    }

    /// Why the current watch list item was skipped, if it is outside the limits.
    private(set) var watchItemLimitNote: String?

    private func findWatchTarget(_ name: String) {
        findTarget(name)
        watchItemLimitNote = targetIndex.flatMap { limitNote($0) }
        if watchItemLimitNote != nil { targetIndex = nil }
    }

    func clearTarget() {
        targetIndex = nil
    }

    /// Objects matching a search, best matches first.
    func search(_ query: String) -> [Int] {
        catalog.search(query)
    }

    /// Port of `findTargetByName()`.
    @discardableResult
    func findTarget(_ name: String) -> Bool {
        targetIndex = catalog.find(name.trimmingCharacters(in: .whitespaces))
        return targetIndex != nil
    }

    /// The Wikipedia button needs a named target and a network connection.
    var isWikiAllowed: Bool {
        guard isOnline, target?.name != nil else { return false }
        switch wikiMode {
        case .never: return false
        case .dayOnly: return !nightMode
        case .always: return true
        }
    }

    var wikipediaURL: URL? {
        guard let name = target?.name else { return nil }
        var c = URLComponents(string: "https://en.wikipedia.org/w/index.php")!
        c.queryItems = [URLQueryItem(name: "search", value: Format.wikipediaSearchTerm(name))]
        return c.url
    }

    // MARK: Visibility

    /// The altitude range objects must be in: the limits, or the horizon.
    var altitudeRange: ClosedRange<Double> { max(minAltitude ?? 0, 0)...(maxAltitude ?? 90) }

    /// Apparent altitude of an object over time, in degrees. Planets and the
    /// Moon move: their positions are computed hourly and interpolated.
    func altitudeFunction(_ index: Int, from start: Date, hours: Double = 24) -> Visibility.Altitude {
        let lat = location.latitude, lon = location.longitude
        let obj = catalog[index]
        var eq: (Date) -> Vec3 = { _ in obj.eq }
        if obj.type == .planet, let planets, let name = obj.name {
            let samples = (0...Int(hours.rounded(.up))).map { h -> Vec3 in
                let p = planets.raDec(of: name, julianDayUTC: Sky.julianDay(start.addingTimeInterval(Double(h) * 3600)),
                                      lat: lat, lon: lon)
                return Sky.equatorial(ra: p.ra, de: p.de)
            }
            eq = { date in
                let t = max(0, min(Double(samples.count - 1), date.timeIntervalSince(start) / 3600))
                let i = min(Int(t), samples.count - 2), f = t - Double(i)
                return normalize(samples[i] * (1 - f) + samples[i + 1] * f)
            }
        }
        return { date in
            let z = Sky.equatorialToENU(date: date, latDegrees: lat, lonDegrees: lon).r2
            return Refraction.apparentAltitude(asin(max(-1, min(1, dot(z, eq(date))))) * rad2deg)
        }
    }

    /// When the object next leaves (or enters) the altitude range, and
    /// whether that is at the top of the range.
    func nextRangeChange(_ index: Int, from date: Date = Date(), hours: Double = 24)
        -> (date: Date, inside: Bool, atTop: Bool)? {
        let altitude = altitudeFunction(index, from: date, hours: hours)
        let range = altitudeRange
        let insideNow = range.contains(altitude(date))
        guard let change = Visibility.nextChange(from: date, hours: hours, inside: { range.contains(altitude($0)) })
        else { return nil }
        // leaving through the top, or entering from above
        let mid = (range.lowerBound + range.upperBound) / 2
        let atTop = altitude(insideNow ? change.addingTimeInterval(30) : change.addingTimeInterval(-30)) > mid
        return (change, !insideNow, atTop)
    }

    /// One line for the target card, such as "Sets below 15° at 23:40 ·
    /// highest at 21:10 (64°)".
    func visibilitySummary(_ index: Int, date: Date = Date()) -> String {
        let range = altitudeRange
        let hasMin = range.lowerBound > 0
        func time(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }
        var parts: [String] = []
        if let c = nextRangeChange(index, from: date) {
            switch (c.inside, c.atTop) {
            case (false, false): parts.append(hasMin ? "Sets below \(Int(range.lowerBound))° at \(time(c.date))" : "Sets at \(time(c.date))")
            case (false, true): parts.append("Rises above \(Int(range.upperBound))° at \(time(c.date))")
            case (true, false): parts.append(hasMin ? "Rises above \(Int(range.lowerBound))° at \(time(c.date))" : "Rises at \(time(c.date))")
            case (true, true): parts.append("Drops below \(Int(range.upperBound))° at \(time(c.date))")
            }
        } else {
            parts.append(range.contains(altitudeFunction(index, from: date)(date)) ? "In range all day" : "Out of range all day")
        }
        let peak = Visibility.highest(from: date, altitude: altitudeFunction(index, from: date, hours: 12))
        if peak.date.timeIntervalSince(date) > 120 && peak.altitude > 0 {
            parts.append("highest at \(time(peak.date)) (\(Int(peak.altitude.rounded()))°)")
        }
        return parts.joined(separator: " · ")
    }

    enum UpNowKind: String, CaseIterable, Identifiable {
        case deepSky, planets, stars
        var id: String { rawValue }
        var label: String {
            switch self {
            case .deepSky: "Deep Sky"
            case .planets: "Planets"
            case .stars: "Stars"
            }
        }
    }

    enum UpNowOrder: String, CaseIterable, Identifiable {
        case brightest, settingSoonest, highest
        var id: String { rawValue }
        var label: String {
            switch self {
            case .brightest: "Brightest"
            case .settingSoonest: "Leaving Soonest"
            case .highest: "Highest"
            }
        }
    }

    struct UpNowItem: Identifiable {
        var index: Int
        var altitude: Double
        /// When it leaves the altitude range, nil if not within 12 hours.
        var leaves: Date?
        var id: Int { index }
    }

    /// Objects inside the altitude range now, at most `limit` of them;
    /// deep-sky objects and stars down to the map's magnitude limits.
    func upNow(_ kind: UpNowKind, order: UpNowOrder, date: Date = Date(), limit: Int = 150) -> [UpNowItem] {
        let toENU = equatorialToENU(date)
        let range = altitudeRange
        var found: [(index: Int, altitude: Double)] = []
        for i in 0..<catalog.count {
            let o = catalog[i]
            switch kind {
            case .deepSky:
                guard o.type != .star && o.type != .planet && o.type != .constellation, o.mag <= Double(dsoMag) else { continue }
            case .planets:
                guard o.type == .planet else { continue }
            case .stars:
                guard o.type == .star, o.name != nil, o.mag <= Double(starMag) else { continue }
            }
            let alt = Refraction.apparentAltitude(asin(max(-1, min(1, (toENU * o.eq).z))) * rad2deg)
            if range.contains(alt) { found.append((i, alt)) }
        }
        if order == .highest {
            found.sort { $0.altitude > $1.altitude }
        } else {
            found.sort { catalog[$0.index].mag < catalog[$1.index].mag }
        }
        var items = found.prefix(order == .settingSoonest ? 400 : limit).map { f -> UpNowItem in
            let alt = altitudeFunction(f.index, from: date, hours: 12)
            let leaves = Visibility.nextChange(from: date, hours: 12, step: 600) { range.contains(alt($0)) }
            return UpNowItem(index: f.index, altitude: f.altitude, leaves: leaves)
        }
        if order == .settingSoonest {
            items.sort { ($0.leaves ?? .distantFuture) < ($1.leaves ?? .distantFuture) }
            items = Array(items.prefix(limit))
        }
        return items
    }

    // MARK: Observing log

    /// The eyepiece in use, from the field of view settings, such as
    /// "25 mm, 48×".
    var eyepieceDescription: String {
        guard eyepieceFocalLength > 0 else { return "" }
        var s = "\(eyepieceFocalLength.formatted(.number.precision(.fractionLength(0...1)))) mm"
        if scopeFocalLength > 0 { s += ", \(Int((scopeFocalLength / eyepieceFocalLength).rounded()))×" }
        return s
    }

    /// The name an object is logged under.
    func logName(_ index: Int) -> String { catalog[index].name ?? catalog[index].displayName }

    func lastObserved(_ index: Int) -> LogEntry? { log.latest(logName(index)) }

    /// How many items of the current watch list have been observed.
    var watchListObservedCount: Int? {
        guard currentList >= 0 else { return nil }
        return watchList.lists[currentList].filter { item in
            catalog.find(item.name).map { lastObserved($0) != nil } ?? false
        }.count
    }

    // MARK: Motor test

    /// The phone's pointing as axis angles in the mount's frame (azimuth
    /// and altitude for an alt-az mount); nil in demo mode.
    func phoneMountAngles() -> (axis1: Double, axis2: Double)? {
        guard !motion.isDemo else { return nil }
        let f = MountModel.frame(telescope.mountType, latitude: location.latitude) * cameraRays().fwd
        return (atan2(f.x, f.y) * rad2deg, asin(max(-1, min(1, f.z))) * rad2deg)
    }

    // MARK: Watch lists

    var currentListName: String { currentList >= 0 ? watchList.names[currentList] : "None" }

    /// Port of `markTarget()`.
    var watchListLabel: String {
        guard currentList >= 0, currentItem >= 0 else { return "" }
        let item = watchList.lists[currentList][currentItem]
        if targetIndex == nil { return "?\(item.name)?" }
        return item.comment.isEmpty ? item.name : "\(item.name) (\(item.comment))"
    }

    func nextWatchList() {
        selectWatchList(currentList + 1 >= watchList.lists.count ? -1 : currentList + 1)
    }

    func prevWatchList() {
        selectWatchList(currentList <= -1 ? watchList.lists.count - 1 : currentList - 1)
    }

    var currentWatchItem: WatchList.Item? {
        guard currentList >= 0, currentItem >= 0 else { return nil }
        return watchList.lists[currentList][currentItem]
    }

    /// Watch list position of the target, such as "2 of 6".
    var watchListPosition: String? {
        guard currentList >= 0, currentItem >= 0 else { return nil }
        return "\(currentItem + 1) of \(watchList.lists[currentList].count)"
    }

    func selectWatchList(_ index: Int) {
        if index < 0 || index >= watchList.lists.count {
            targetIndex = nil
            currentList = -1
            currentItem = -1
            currentItemTarget = nil
        } else {
            currentList = index
            currentItem = 0
            findWatchTarget(watchList.lists[index][0].name)
            currentItemTarget = targetIndex
        }
    }

    /// Port of `watchListItemUpdate()`.
    func watchListStep(_ offset: Int) {
        guard currentList >= 0, currentList < watchList.lists.count else { return }
        let list = watchList.lists[currentList]
        // if another object was selected meanwhile, first return to the current item
        let step = currentItemTarget != targetIndex ? 0 : offset
        currentItem = (currentItem + step + list.count) % list.count
        findWatchTarget(list[currentItem].name)
        currentItemTarget = targetIndex
    }

    /// Returns the names that were not found; the list is saved only when empty.
    func saveWatchList(_ text: String) -> [String] {
        let (wl, notFound) = WatchList.parse(text) { catalog.contains(normalizedName: $0) }
        guard notFound.isEmpty else { return notFound }
        selectWatchList(-1)
        watchList = wl
        watchListText = text
        defaults.set(text, forKey: "watch_list")
        return []
    }

    // MARK: User objects

    /// Returns error messages; the objects are saved only when there are none.
    func saveUserObjects(_ text: String) -> [String] {
        let (objects, errors) = UserObjects.parse(text, existing: catalog.baseNames)
        guard errors.isEmpty else { return errors }
        let targetName = target?.name
        catalog.setUserObjects(objects)
        userObjectsText = text
        defaults.set(text, forKey: "user_dso")
        if let t = targetIndex, t >= catalog.count || catalog[t].name != targetName {
            targetIndex = nil
        }
        if let a = alignIndex, a >= catalog.count { alignIndex = nil }
        return []
    }
}
