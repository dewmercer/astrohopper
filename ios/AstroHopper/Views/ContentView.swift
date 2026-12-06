import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSettings = false
    @State private var showSearch = false
    @State private var showOnboarding = false
    @State private var wikiURL: URL?

    private var theme: Theme { Theme(night: model.nightMode) }

    var body: some View {
        ZStack {
            if model.cameraView {
                CameraPreview(layer: model.camera.layer)
                    .ignoresSafeArea()
            }
            SkyMapView()
                .ignoresSafeArea()
            VStack(spacing: 12) {
                StatusCapsule()
                Spacer()
                HStack(alignment: .bottom) {
                    Spacer()
                    VStack(spacing: 10) {
                        CameraButton()
                        NightLockButton()
                        ZoomControl()
                    }
                }
                if model.cameraView {
                    CameraControls()
                }
                if model.selectMode == .confirm {
                    ConfirmAlignCard()
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if model.isAligningNextStar || model.alignSuggestion != nil {
                    AlignStepCard()
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if model.target != nil || model.currentList >= 0 {
                    TargetCard(wikiURL: $wikiURL)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                BottomBar(showSearch: $showSearch, showSettings: $showSettings)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 4)
            .animation(.snappy, value: model.targetIndex)
            .animation(.snappy, value: model.isAligningNextStar)
            .animation(.snappy, value: model.selectMode)
        }
        .themed(theme)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .sensoryFeedback(.success, trigger: model.alignSamples.count) { old, new in new > old }
        .sensoryFeedback(.impact(weight: .light), trigger: model.guideInFinder) { _, inside in inside }
        .sensoryFeedback(.impact(weight: .heavy), trigger: model.guideInEyepiece) { _, inside in inside }
        .sensoryFeedback(.selection, trigger: model.targetIndex)
        .sheet(isPresented: $showSettings) {
            SettingsView(showOnboarding: $showOnboarding).themed(theme)
        }
        .sheet(isPresented: $showSearch) {
            SearchView().themed(theme)
        }
        .sheet(isPresented: $showOnboarding) {
            OnboardingView().themed(theme)
        }
        .sheet(item: $wikiURL) { url in
            SafariView(url: url).ignoresSafeArea()
        }
        .onAppear {
            model.start()
            showOnboarding = model.showTutorial
            UIApplication.shared.isIdleTimerDisabled = true
            if model.nightLocked { ScreenBrightness.dim() }
            model.camera.nightTint = model.nightMode
            if model.cameraView { model.camera.start() }
        }
        .onChange(of: model.nightMode) { _, night in model.camera.nightTint = night }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                model.motion.start(trueNorth: model.location.authorized)
                UIApplication.shared.isIdleTimerDisabled = true
                if model.nightLocked { ScreenBrightness.dim() }
                if model.cameraView { model.camera.start() }
            } else if phase == .background {
                model.motion.stop()
                model.camera.stop()
                ScreenBrightness.restore()
                // the limit and meridian checks can't run in the background
                let app = UIApplication.shared
                let task = app.beginBackgroundTask()
                Task {
                    await model.telescope.stopForBackground()
                    app.endBackgroundTask(task)
                }
            }
        }
        .onChange(of: model.nightLocked) { _, on in
            if on { ScreenBrightness.dim() } else { ScreenBrightness.restore() }
        }
        .onChange(of: model.motion.joltCount) { model.phoneWasBumped() }
        .task {
            while !Task.isCancelled {
                model.tick()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task {
            while !Task.isCancelled {
                model.updateProximity()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        .alert("Unable to Load Data", isPresented: .constant(model.loadError != nil)) {
            Button("OK") { model.loadError = nil }
        } message: {
            Text(model.loadError ?? "")
        }
    }
}

// MARK: Sky map

private struct SkyMapView: View {
    @Environment(AppModel.self) private var model
    @State private var lastDrag: CGSize?
    @State private var pinchStartFOV: Double?

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
                Canvas { ctx, size in
                    SkyRenderer(model: model, size: size, date: timeline.date).draw(&ctx)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture().onEnded { value in
                    model.tap(x: value.location.x, y: value.location.y)
                }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 4).onChanged { value in
                    let prev = lastDrag ?? .zero
                    model.drag(dx: value.translation.width - prev.width,
                               dy: value.translation.height - prev.height, size: geo.size)
                    lastDrag = value.translation
                }.onEnded { _ in lastDrag = nil }
            )
            .simultaneousGesture(
                MagnifyGesture().onChanged { value in
                    if pinchStartFOV == nil { pinchStartFOV = model.pinchStart }
                    model.pinch(startFOV: pinchStartFOV!, scale: value.magnification)
                }.onEnded { _ in pinchStartFOV = nil }
            )
            .accessibilityLabel("Sky map")
            .accessibilityHint(model.waitingForAlign ? "Tap the star the telescope points at" : "Tap an object to select it")
        }
    }
}

// MARK: Status

private struct StatusCapsule: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                status
                if model.isAligningNextStar && model.selectMode == .align {
                    Button("Done") { model.finishAlign() }
                        .font(.subheadline.weight(.semibold))
                } else if model.selectMode != .target {
                    Button("Cancel") { model.cancelAlign() }
                        .font(.subheadline.weight(.semibold))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .floatingBackground(theme, in: Capsule())

            HStack(spacing: 8) {
                TimelineView(.periodic(from: .now, by: 0.2)) { tl in
                    let p = model.pointing(at: tl.date)
                    Text("Alt \(p.alt, format: .number.precision(.fractionLength(1)))°  Az \(p.az, format: .number.precision(.fractionLength(1)))°")
                        .monospacedDigit()
                }
                if !model.location.hasFix {
                    Label("No Location", systemImage: "location.slash")
                }
                if model.motion.isDemo {
                    Label("Demo: Drag to Move", systemImage: "hand.draw")
                }
            }
            .font(.caption)
            .lineLimit(1)
            .foregroundStyle(theme.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .floatingBackground(theme, in: Capsule())

            if model.telescope.enabled {
                TelescopeChip()
                    .font(.caption)
                    .lineLimit(2)
                    .foregroundStyle(theme.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .floatingBackground(theme, in: Capsule())
            }
        }
        .padding(.top, 8)
    }

    @ViewBuilder
    private var status: some View {
        switch model.selectMode {
        case .confirm:
            Label("Center \(model.alignObject?.displayName ?? "the star"), then tap Aligned", systemImage: "scope")
                .font(.subheadline.weight(.semibold))
        case .align:
            if model.isAligningNextStar {
                Label("Aim at star \(model.alignSamples.count + 1) of \(model.alignStarsRequired), then tap it",
                      systemImage: "scope")
                    .font(.subheadline.weight(.semibold))
            } else if let s = model.alignSuggestion {
                Label("Aim at \(model.catalog[s].displayName), then tap it", systemImage: "scope")
                    .font(.subheadline.weight(.semibold))
            } else {
                Label("Tap the star you're pointing at", systemImage: "scope")
                    .font(.subheadline.weight(.semibold))
            }
        case .target:
            if model.aligned && model.alignSamples.count >= 2 {
                HStack(spacing: 6) {
                    Label("Aligned on \(model.alignSamples.count) stars", systemImage: "checkmark.circle.fill")
                    if let e = model.alignmentError {
                        Text("±\(e, format: .number.precision(.fractionLength(e < 1 ? 2 : 1)))°")
                            .foregroundStyle(theme.secondary)
                            .monospacedDigit()
                    }
                }
                .font(.subheadline.weight(.semibold))
                .accessibilityElement(children: .combine)
            } else if model.aligned {
                Label("Aligned on \(model.alignObject?.displayName ?? "star")", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
            } else {
                Label("Not Aligned", systemImage: "exclamationmark.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.secondary)
            }
        }
    }
}

// MARK: Zoom

private struct ZoomControl: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            Button { model.zoomIn() } label: {
                Image(systemName: "plus").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Zoom In")
            Group {
                if model.cameraView {
                    Text("\(model.camera.zoom.formatted(.number.precision(.fractionLength(0...1))))×")
                        .accessibilityLabel("Camera zoom \(model.camera.zoom.formatted(.number.precision(.fractionLength(0...1))))")
                } else {
                    Text("\(Int(model.fov))°")
                        .accessibilityLabel("Field of view \(Int(model.fov)) degrees")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(theme.secondary)
            Button { model.zoomOut() } label: {
                Image(systemName: "minus").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Zoom Out")
        }
        .font(.body.weight(.semibold))
        .floatingBackground(theme, in: Capsule())
    }
}

// MARK: Target card

private struct TargetCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Binding var wikiURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let target = model.target, let index = model.targetIndex {
                header(target)
                DirectionReadout()
                TimelineView(.periodic(from: .now, by: 60)) { tl in
                    Text(model.visibilitySummary(index, date: tl.date))
                        .font(.footnote)
                        .foregroundStyle(theme.secondary)
                }
                AlignmentWarningRow()
            } else if let item = model.currentWatchItem {
                Group {
                    if let note = model.watchItemLimitNote {
                        Label("\(item.name): \(note.prefix(1).lowercased() + note.dropFirst())",
                              systemImage: "arrow.up.and.down.text.horizontal")
                    } else {
                        Label("\(item.name) is not in the catalog", systemImage: "questionmark.circle")
                    }
                }
                .foregroundStyle(theme.secondary)
            }
            actions
            if model.telescope.enabled && model.telescope.isConnected {
                telescopeControls
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .floatingBackground(theme, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func header(_ target: SkyObject) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: target.type.symbol)
                .font(.title2)
                .foregroundStyle(theme.accent)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(target.displayName).font(.title3.bold())
                Text(target.summary).font(.subheadline).foregroundStyle(theme.secondary)
                if let comment = model.currentWatchItem?.comment, !comment.isEmpty {
                    Text(comment).font(.subheadline).italic()
                }
                if !target.altNames.isEmpty {
                    Text(target.altNames.joined(separator: ", "))
                        .font(.footnote)
                        .foregroundStyle(theme.secondary)
                }
                if let index = model.targetIndex, let seen = model.lastObserved(index) {
                    Label("Observed \(seen.date.formatted(date: .abbreviated, time: .omitted))", systemImage: "checkmark.seal")
                        .font(.footnote)
                        .foregroundStyle(theme.accent)
                }
            }
            Spacer(minLength: 0)
            Button {
                model.clearTarget()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.secondary)
            .accessibilityLabel("Clear Target")
        }
    }

    @State private var showPad = false

    @ViewBuilder
    private var telescopeControls: some View {
        let scope = model.telescope
        HStack(spacing: 12) {
            if scope.activity == .slewing {
                Button(role: .destructive) {
                    scope.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
            } else if let index = model.targetIndex {
                Button {
                    model.slew(to: index)
                } label: {
                    Label("GoTo", systemImage: "scope")
                }
                .disabled(!scope.isAligned || model.isOutsideLimits(index))
            }
            Button {
                scope.setTracking(!scope.trackAfterGoto)
            } label: {
                Label("Track", systemImage: scope.trackAfterGoto ? "checkmark.circle.fill" : "circle")
            }
            .accessibilityLabel("Tracking")
            .accessibilityValue(scope.trackAfterGoto ? "On" : "Off")
            .accessibilityHint("Keeps the telescope following the object after GoTo")
            Spacer(minLength: 0)
            Button {
                withAnimation(.snappy) { showPad.toggle() }
            } label: {
                Label("Adjust", systemImage: showPad ? "chevron.down" : "dpad")
            }
        }
        .buttonStyle(.bordered)
        if showPad { SlewPad() }
    }

    private var actions: some View {
        HStack(spacing: 12) {
            if model.currentList >= 0 {
                Button { model.watchListStep(-1) } label: {
                    Image(systemName: "chevron.left").frame(width: 32, height: 32)
                }
                .accessibilityLabel("Previous in List")
                VStack(spacing: 0) {
                    Text(model.currentListName).font(.subheadline.weight(.semibold))
                    Text([model.watchListPosition, model.watchListObservedCount.map { "\($0) seen" }]
                            .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(theme.secondary)
                }
                Button { model.watchListStep(1) } label: {
                    Image(systemName: "chevron.right").frame(width: 32, height: 32)
                }
                .accessibilityLabel("Next in List")
            }
            Spacer(minLength: 0)
            if let index = model.targetIndex {
                Button {
                    logging = LogTarget(index: index)
                } label: {
                    Label("Observed", systemImage: model.lastObserved(index) != nil ? "checkmark.seal.fill" : "checkmark.seal")
                }
                .buttonStyle(.bordered)
                .accessibilityHint("Adds this object to your observing log")
            }
            if model.isWikiAllowed {
                Button {
                    wikiURL = model.wikipediaURL
                } label: {
                    Label("Wikipedia", systemImage: "book")
                }
                .buttonStyle(.bordered)
            }
        }
        .buttonStyle(.borderless)
        .sheet(item: $logging) { target in
            LogEntryEditor(entry: LogEntry(name: model.logName(target.index), date: Date(),
                                           eyepiece: model.eyepieceDescription, note: ""), isNew: true)
                .themed(theme)
        }
    }

    private struct LogTarget: Identifiable {
        let index: Int
        var id: Int { index }
    }

    @State private var logging: LogTarget?
}

/// How far to move the telescope toward the target or suggested star, and
/// whether it is already in the finder or eyepiece.
private struct DirectionReadout: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { tl in
            let p = model.pointing(at: tl.date)
            HStack(spacing: 24) {
                if let up = p.up, let right = p.right {
                    Label {
                        Text("\(abs(up), format: .number.precision(.fractionLength(1)))°")
                    } icon: {
                        Image(systemName: up >= 0 ? "arrow.up" : "arrow.down")
                    }
                    .accessibilityLabel("\(up >= 0 ? "Up" : "Down") \(abs(up), format: .number.precision(.fractionLength(1))) degrees")
                    Label {
                        Text("\(abs(right), format: .number.precision(.fractionLength(1)))°")
                    } icon: {
                        Image(systemName: right >= 0 ? "arrow.right" : "arrow.left")
                    }
                    .accessibilityLabel("\(right >= 0 ? "Right" : "Left") \(abs(right), format: .number.precision(.fractionLength(1))) degrees")
                }
                Spacer(minLength: 0)
                if model.guideInEyepiece || model.guideInFinder {
                    Text(model.guideInEyepiece ? "In Eyepiece" : "In Finder")
                        .font(.subheadline.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .overlay(Capsule().stroke(lineWidth: 1.5))
                }
            }
            .font(.title2.weight(.semibold).monospacedDigit())
            .foregroundStyle(theme.night ? Color.red : Color.green)
        }
    }
}

// MARK: Alignment step

/// Between the stars of a multi-star alignment: the suggested next star and
/// how to get there.
private struct AlignStepCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    /// Re-aligning near the target, rather than adding a star.
    private var firstStar: Bool { model.alignSamples.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "scope")
                    .font(.title2)
                    .foregroundStyle(theme.accent)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(firstStar ? "Align near \(model.target?.displayName ?? "the target")"
                                   : "Alignment star \(model.alignSamples.count + 1) of \(model.alignStarsRequired)")
                        .font(.subheadline)
                        .foregroundStyle(theme.secondary)
                    if let s = model.alignSuggestion {
                        let star = model.catalog[s]
                        Text(star.displayName).font(.title3.bold())
                        Text(firstStar
                             ? "Point the telescope at \(star.displayName), close to your target, then tap it on the map."
                             : "Point the telescope at \(star.displayName), then tap it on the map. Any other bright star far from the first works too.")
                            .font(.footnote)
                            .foregroundStyle(theme.secondary)
                    } else {
                        Text("Choose a Bright Star").font(.title3.bold())
                        Text("No bright star is well placed right now. Point at any bright star far from the first and tap it.")
                            .font(.footnote)
                            .foregroundStyle(theme.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            if model.alignSuggestion != nil {
                DirectionReadout()
            }
            HStack {
                if let s = model.alignSuggestion {
                    Button("Other Star") { model.suggestAnotherStar() }
                    if model.telescope.isConnected && model.telescope.isAligned {
                        Button("Slew There") { model.slew(to: s) }
                            .disabled(model.telescope.activity == .slewing)
                    }
                }
                Spacer()
                if firstStar {
                    Button("Cancel") { model.cancelAlign() }
                } else {
                    Button("Done") { model.finishAlign() }
                        .accessibilityHint("Finishes the alignment with the stars aligned so far")
                }
            }
            .buttonStyle(.bordered)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .floatingBackground(theme, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

// MARK: Confirm alignment

/// After choosing the alignment star: the button that tells the app the
/// telescope is centered on it.
private struct ConfirmAlignCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "scope")
                    .font(.title2)
                    .foregroundStyle(theme.accent)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    if model.alignStarsRequired > 1 {
                        Text("Alignment star \(model.alignSamples.count + 1) of \(model.alignStarsRequired)")
                            .font(.subheadline)
                            .foregroundStyle(theme.secondary)
                    }
                    Text(model.alignObject?.displayName ?? "Star").font(.title3.bold())
                    Text("Center it in the eyepiece, then tap Aligned. To use a different star, tap it on the map.")
                        .font(.footnote)
                        .foregroundStyle(theme.secondary)
                }
                Spacer(minLength: 0)
            }
            if model.telescope.enabled && model.telescope.isConnected {
                SlewPad()
            }
            Button {
                model.confirmAlign()
            } label: {
                Label("Aligned", systemImage: "checkmark")
            }
            .buttonStyle(AlignedButtonStyle(theme: theme) { model.alignButtonPressed() })
            .accessibilityHint("Tells the app the telescope is centered on \(model.alignObject?.displayName ?? "the star")")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .floatingBackground(theme, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

/// A large capsule button that reports the moment a finger lands on it.
private struct AlignedButtonStyle: ButtonStyle {
    let theme: Theme
    let onPress: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 54)
            .foregroundStyle(theme.night ? Color.red : Color.white)
            .background(theme.night ? Color.black : Color.accentColor, in: Capsule())
            .overlay(Capsule().stroke(theme.night ? Color.red : Color.clear, lineWidth: 2))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
            .onChange(of: configuration.isPressed) { _, pressed in
                if pressed { onPress() }
            }
    }
}

// MARK: Bottom bar

private struct BottomBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Binding var showSearch: Bool
    @Binding var showSettings: Bool

    var body: some View {
        HStack(spacing: 0) {
            if model.isAligningNextStar && model.selectMode == .align {
                barButton("Done", symbol: "checkmark") { model.finishAlign() }
            } else {
                barButton(model.selectMode == .target ? "Align" : "Cancel",
                          symbol: model.selectMode == .target ? "scope" : "xmark") {
                    if model.selectMode == .target { model.align() } else { model.cancelAlign() }
                }
            }
            barButton("Search", symbol: "magnifyingglass") { showSearch = true }
            listMenu
            compassButton
            barButton("Settings", symbol: "gearshape") { showSettings = true }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .floatingBackground(theme, in: Capsule())
    }

    private func barButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.title3)
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(theme.accent)
    }

    private var listMenu: some View {
        Menu {
            Picker("Watch List", selection: Binding(
                get: { model.currentList },
                set: { model.selectWatchList($0) }
            )) {
                Text("None").tag(-1)
                ForEach(Array(model.watchList.names.enumerated()), id: \.offset) { i, name in
                    Text(name).tag(i)
                }
            }
            if model.watchList.names.isEmpty {
                Text("No watch lists yet. Create them in Settings.")
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: model.currentList >= 0 ? "list.bullet.rectangle.fill" : "list.bullet.rectangle")
                    .font(.title3)
                Text("Lists").font(.caption2)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        .foregroundStyle(theme.accent)
    }

    @ViewBuilder
    private var compassButton: some View {
        if !model.compassAvailable {
            VStack(spacing: 3) {
                Image(systemName: "location.slash").font(.title3)
                Text("No Compass").font(.caption2)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .foregroundStyle(theme.secondary)
            .accessibilityElement(children: .combine)
        } else if model.useCompass {
            barButton("Compass", symbol: "location.north.line.fill") { model.manualMode() }
                .accessibilityHint("Switches to manual mode, where you drag the map to set the azimuth")
        } else {
            barButton("Manual", symbol: "hand.draw") { model.compassMode() }
                .accessibilityHint("Switches to compass mode")
        }
    }
}

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}

// MARK: Alignment warning

/// Says when the alignment may no longer be accurate, with a way to fix it.
private struct AlignmentWarningRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { tl in
            if let warning = model.alignmentWarning(date: tl.date) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                    VStack(alignment: .leading, spacing: 6) {
                        Text(warning).font(.footnote)
                        HStack(spacing: 16) {
                            if let t = model.targetIndex, let star = model.starNear(t, date: tl.date) {
                                Button("Align on \(model.catalog[star].displayName)") { model.realignNearTarget() }
                            }
                            Button("Dismiss") { model.dismissAlignmentWarning() }
                        }
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.borderless)
                    }
                }
                .foregroundStyle(theme.night ? Color.red : Color.orange)
            }
        }
    }
}

// MARK: Night vision lock

private struct NightLockButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        Button {
            model.toggleNight()
        } label: {
            Image(systemName: model.nightMode ? "moon.fill" : "moon")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .overlay(alignment: .bottomTrailing) {
                    if model.nightLocked {
                        Image(systemName: "lock.fill").font(.system(size: 10, weight: .bold)).padding(6)
                    }
                }
        }
        .floatingBackground(theme, in: Circle())
        .accessibilityLabel("Night Mode")
        .accessibilityValue(model.nightLocked ? "On, locked" : model.nightMode ? "On" : "Off")
        .accessibilityHint(model.nightLocked ? "Locked. Turn off Night Vision Lock in Settings to leave night mode."
                           : model.nightMode ? "Turns night mode off" : "Turns night mode on")
    }
}

/// Dims the screen for night vision, and puts it back afterwards.
@MainActor
enum ScreenBrightness {
    private static var saved: CGFloat?

    private static var screen: UIScreen? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
    }

    static func dim() {
        guard let screen else { return }
        if saved == nil { saved = screen.brightness }
        screen.brightness = 0
    }

    static func restore() {
        guard let value = saved, let screen else { return }
        screen.brightness = value
        saved = nil
    }
}

// MARK: Camera view

private struct CameraButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        Button {
            model.cameraView.toggle()
        } label: {
            Image(systemName: model.cameraView ? "camera.fill" : "camera")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
        }
        .floatingBackground(theme, in: Circle())
        .accessibilityLabel("Camera View")
        .accessibilityValue(model.cameraView ? "On" : "Off")
        .accessibilityHint("Shows the camera image behind the map, with crosshairs in the center")
    }
}

/// Exposure controls for the camera image, or why there is no image.
private struct CameraControls: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        @Bindable var camera = model.camera
        HStack(spacing: 12) {
            switch camera.status {
            case .denied:
                Label("Allow camera access for AstroHopper in the iPhone's Settings.", systemImage: "camera.badge.ellipsis")
                    .font(.footnote)
            case .unavailable:
                Label("No camera is available.", systemImage: "video.slash")
                    .font(.footnote)
            default:
                Button {
                    camera.autoExposure.toggle()
                } label: {
                    Text("Auto")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(camera.autoExposure ? theme.accent.opacity(0.3) : .clear, in: Capsule())
                        .overlay(Capsule().stroke(theme.accent.opacity(0.6), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Automatic exposure")
                .accessibilityValue(camera.autoExposure ? "On" : "Off")
                Spacer(minLength: 0)
                Menu {
                    Picker("Exposure Time", selection: manual(\.exposureTime, choices: camera.exposureTimeChoices)) {
                        ForEach(camera.exposureTimeChoices, id: \.self) {
                            Text(CameraController.formatExposure($0)).tag($0)
                        }
                    }
                } label: {
                    Text(CameraController.formatExposure(camera.effectiveExposure.duration))
                        .font(.footnote.weight(.semibold).monospacedDigit())
                }
                .opacity(camera.autoExposure ? 0.5 : 1)
                .accessibilityLabel("Exposure time")
                .accessibilityValue(CameraController.formatExposure(camera.effectiveExposure.duration))
                Menu {
                    Picker("ISO", selection: manual(\.iso, choices: camera.isoChoices)) {
                        ForEach(camera.isoChoices, id: \.self) {
                            Text(CameraController.formatISO($0)).tag($0)
                        }
                    }
                } label: {
                    Text(CameraController.formatISO(camera.effectiveExposure.iso))
                        .font(.footnote.weight(.semibold).monospacedDigit())
                }
                .opacity(camera.autoExposure ? 0.5 : 1)
                .accessibilityLabel("ISO")
                .accessibilityValue("\(Int(camera.effectiveExposure.iso.rounded()))")
            }
        }
        .foregroundStyle(theme.accent)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .floatingBackground(theme, in: Capsule())
    }

    /// Choosing a manual setting turns Auto off.
    private func manual(_ key: ReferenceWritableKeyPath<CameraController, Double>,
                        choices: [Double]) -> Binding<Double> {
        let camera = model.camera
        return Binding(get: { CameraController.nearest(camera[keyPath: key], in: choices) }, set: {
            camera[keyPath: key] = $0
            camera.autoExposure = false
        })
    }
}

/// Shows the camera's frames, which are drawn into a layer.
private struct CameraPreview: UIViewRepresentable {
    let layer: CALayer

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.backgroundColor = .black
        view.layer.addSublayer(layer)
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {}

    final class HostView: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.sublayers?.forEach { $0.frame = bounds }
            CATransaction.commit()
        }
    }
}
