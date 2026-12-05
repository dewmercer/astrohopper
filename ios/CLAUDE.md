# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Astro Hopper (the iOS app; "AstroHopper" in code, bundle IDs and folders) is a native SwiftUI app for star-hopping with a phone strapped to a telescope. It works like digital setting circles, using the phone's gyroscope, gravity and compass sensors. It can optionally drive a Celestron mount through a SkyPortal WiFi module. It began as a port of the web app in the repository root; new work goes into the iOS app only.

The app must work fully offline and must never contact external services. The only allowed network use is the telescope's WiFi module on the local network and the Wikipedia pages the user opens. Camera frames and the observing log stay on the device.

## Build / test

Paths are relative to `ios/`. Requirements: Xcode 27, XcodeGen, Python 3, and the repository's git submodules (`git submodule update --init` from the repo root).

```sh
xcodegen generate     # regenerate AstroHopper.xcodeproj from project.yml after adding or removing files
xcodebuild -project AstroHopper.xcodeproj -scheme AstroHopper \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' test
# one test: add -only-testing:AstroHopperTests/ParsingTests/parsesRA
```

- **Project file:** `AstroHopper.xcodeproj` is generated. Edit `project.yml` instead, including the Info.plist keys such as the camera, location and local network usage strings.
- **Data generation:** a pre-build script runs `Tools/generate_data.py`. It imports the root `create_data.py`, reads the submodules and `../vsop87a_combined.js`, and writes `AstroHopper/Generated/catalog.json` and `vsop87a.json`, which are gitignored. The build fails without the submodules.
- **Simulator:** it has no gyroscope or camera, so the app runs in demo mode, where dragging moves a virtual telescope. Telescope tests drive `FakeSkyPortal` over loopback TCP, so no mount is needed.
- **Stuck tests:** if `xcodebuild test` hangs in `simctl diagnose`, kill it and restart the simulator (`xcrun simctl shutdown`/`boot`).
- **Device installs:** `xcodebuild … -destination id=<UDID> -allowProvisioningUpdates build`, then `xcrun devicectl device install app` and `xcrun devicectl device process launch`. Wireless installs need the Mac and iPhone on a network where they can see each other; public WiFi usually blocks this, and a cable always works.

## Architecture

- **`Model/AppModel.swift`** is the central `@MainActor @Observable` state. It holds settings (persisted in `UserDefaults`, mostly under the web app's old localStorage key names), the pointing model, alignment, targets, watch lists, altitude limits, the observing log and the camera view. Views read it from the environment.
- **Pointing:**
  - `MotionTracker` gives tilt, compass yaw and a separate gyro-only yaw, and keeps a 2 s history so **Aligned** can use the attitude from just before the tap.
  - `CameraRays` turns an attitude into the view direction: the phone's top edge tilted by `phoneAngle`, or the back camera in camera view (`pointingAxis`).
  - `PointingModel` (`Alignment.swift`) is the alignment: a world rotation plus the tube axis in phone coordinates. One star uses `Alignment.oneStar`; two or three stars use `Alignment.fit`, a Gauss-Newton fit around the nominal axis.
- **Sky positions:** `Sky.equatorialToENU` uses east-north-up coordinates throughout. Use `AppModel.skyENU` wherever an object's on-sky position matters, since it applies refraction. The catalog is grouped by type and sorted by magnitude, so the renderer can skip the rest of a group (`typeEnd`).
- **Rendering:** `SkyRenderer` draws each frame into a SwiftUI `Canvas` at 30 Hz. `Projection` is orthographic for the map and rectilinear in camera view. Tap targets go into `HitTargets`, which is not observed.
- **Telescope (optional):**
  - `AUX.swift` and `AUXClient.swift` implement Celestron's AUX protocol over TCP port 2000, following the INDI `celestronaux` driver.
  - `Mount.swift` fits the mount with the same pointing model in the mount's frame, with the celestial pole as "up" for equatorial mounts.
  - `TelescopeController` handles connection, goto, tracking, the slew pad and the safety checks. These checks are altitude limits (including the predicted path), meridian flips, stopping when the app goes to the background, and per-axis reversal applied at the AUX boundary.
- **`Model/Observing.swift`:** refraction, rise/set and limit-crossing times (`Visibility`), and the on-device `ObservingLog`.
- **`Model/CameraController.swift`:** the capture session runs on its own queue. Frames go through Core Image for the night tint and digital gain, and are drawn into a `CALayer` behind the map.
- **Name:** users see "Astro Hopper" (two words): `CFBundleDisplayName`, usage strings, UI text and `Help.md`. Credits to Artyom Beilis keep the original "AstroHopper", as do the web app, identifiers and paths.
- **Docs:** `AstroHopper/Resources/Help.md` is the in-app user guide, and `README.md` covers design notes and how the app differs from the web version. Update both when behavior changes.

## Conventions and pitfalls

- **Swift 6 strict concurrency:** builds must have no warnings. Background work (capture, networking) lives in non-isolated types and hands results to the main actor.
- **Clamping in `didSet`:** in an `@Observable` class, assigning a property inside its own `didSet` runs the `didSet` again. An unconditional clamp there loops forever. Clamp with a guard that reassigns and returns (see `AppModel.phoneAngle`).
- **Altitude limits:** they apply to selection everywhere — map taps, search, watch lists and alignment suggestions — not only to the telescope.
- **Tests:** they use Swift Testing (`AstroHopperTests/AstroHopperTests.swift`). Tests that change settings must restore them, because they persist to the simulator's `UserDefaults`. Pass `ObservingLog(url: nil)` to keep the log in memory.
