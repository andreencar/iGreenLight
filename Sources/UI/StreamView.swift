import SwiftUI
import MetalKit
#if os(macOS)
import AppKit

enum StreamWindow {
    nonisolated(unsafe) static weak var current: NSWindow?
}
#else
import GameController
#endif

/// Owns a StreamSession for the lifetime of the stream window.
struct StreamContainer: View {
    let target: StreamTarget
    @EnvironmentObject var auth: AuthManager
    @State private var session: StreamSession?
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif

    var body: some View {
        Group {
            #if DEBUG
            if auth.demo {
                StreamMenuDemo(target: target)
            } else {
                liveStream
            }
            #else
            liveStream
            #endif
        }
        #if os(iOS)
        .onChange(of: scenePhase) { _, phase in
            // Key and button releases don't arrive while the app isn't in front.
            if phase != .active { session?.releaseKeyboardAndMouse() }
            if phase == .background { StreamScreen.appEnteredBackground() } else if phase == .active { StreamScreen.appBecameActive() }
        }
        #endif
        .navigationTitle(target.name)
    }

    private var liveStream: some View {
        Group {
            if let session { StreamView(session: session) } else { Color.black }
        }
        .onAppear {
            if session == nil {
                let s = StreamSession(target: target, auth: auth)
                session = s
                s.start()
            }
        }
        .onDisappear { session?.stop() }
    }
}

#if DEBUG
/// The demo takes the same settings path, without starting a stream or contacting a console.
private struct StreamMenuDemo: View {
    let target: StreamTarget
    @Environment(\.dismiss) private var dismiss
    @State private var open = true
    @State private var showStats = false
    #if os(iOS)
    @State private var touchControls = false
    #endif

    var body: some View {
        ZStack {
            ConsoleBackdrop().saturation(0).ignoresSafeArea()
            #if os(iOS)
            StreamMenu(target: target, session: nil, isOpen: $open, showStats: $showStats, touchControls: $touchControls)
            #else
            StreamMenu(target: target, session: nil, isOpen: $open, showStats: $showStats)
            #endif
        }
        .preferredColorScheme(.dark)
        .padKeyboard()
        .onChange(of: open) { if !open { dismiss() } }
    }
}
#endif

struct StreamView: View {
    @ObservedObject var session: StreamSession
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var showStats = AppSettings.shared.showStats
    @State private var isFullScreen = false
    #if os(macOS)
    // Hide the labels before AppKit takes its first window snapshot.
    @State private var launchLabelsReady = !AppSettings.shared.startFullscreen
    #else
    private let launchLabelsReady = true
    #endif
    /// The options panel (sliders button, or Menu held down on a controller).
    @State private var menuOpen = false
    #if os(macOS)
    @StateObject private var autoHide = ControlsAutoHide()
    #endif
    #if os(iOS)
    /// On-screen gamepad: on while no controller is connected (if the setting allows), or toggled from the controls.
    @State private var touchControls = AppSettings.shared.touchControls && !GamepadInput.anyConnected
    @State private var controllerConnected = GamepadInput.anyConnected
    /// The stream area is at least as wide as it is tall. The app asks for landscape, but a window can still be
    /// tall: the inner display of iPhone Duo doesn't honour the request, nor does an iPad window in Split View.
    @State private var wide = true
    /// The top of the device (Dynamic Island) is on the right.
    @State private var cameraOnRight = false
    /// The buttons over the picture are up: they fade out after a while ("Hide the controls over the stream")
    /// and a tap on the picture brings them back.
    @State private var controlsRevealed = true
    /// Counts the taps that bring the buttons back: each one starts the wait again.
    @State private var reveals = 0
    #endif

    // The body is split into `layers` and three groups of modifiers: as one expression it is more than the Swift
    // compiler in Xcode 26 will type-check.
    var body: some View {
        platformBehaviour(pictureSettingsBehaviour(settingsBehaviour(inputBehaviour(layers))))
    }

    private var layers: some View {
        ZStack {
            // The picture runs edge to edge; on the iPhone the overlays stay inside the safe area
            // (clear of the Dynamic Island and the rounded corners).
            Group {
                Color.black
                if let renderer = session.renderer {
                    #if os(macOS)
                    MetalVideoView(renderer: renderer, onClick: { session.mouse.capture() })
                    #else
                    MetalVideoView(renderer: renderer)
                    #endif
                }
            }
            .ignoresSafeArea()
            #if os(iOS)
            // Under the on-screen gamepad, which takes only the touches on its sticks and buttons: a tap anywhere
            // else on the picture lands here.
            Color.clear.contentShape(Rectangle()).ignoresSafeArea().onTapGesture { pictureTapped() }
            if touchControls, !passive, session.phase == .streaming { TouchGamepadOverlay() }
            #endif
            if session.target.kind != .home || session.phase.isTerminal || session.phase == .streaming {
                statusOverlay
                #if os(iOS)
                if controlsOnSide { sideControls } else { floatingControls }
                #else
                floatingControls
                #endif
            }
            if showStats, session.phase == .streaming { statsOverlay }
            if settings.frameCounter, session.phase == .streaming { frameCounterOverlay }
            if settings.diagnosticsEnabled, settings.diagnosticsOverlay, session.phase == .streaming, !session.diagnosticsLines.isEmpty { diagnosticsOverlay }
            if session.target.kind == .home, !session.phase.isTerminal {
                RemotePlayLaunch(name: session.target.name, phase: session.phase, labelsReady: launchLabelsReady) {
                    guard session.phase != .streaming else { return }
                    session.stop()
                    dismiss()
                }
            }
            if menuOpen { streamMenu }
            if let d = session.dialog { dialogCard(d) }
            #if os(macOS)
            PhonePadCard()
            #endif
        }
        .preferredColorScheme(.dark)
    }

    /// Before and after the stream the controller drives these screens (B cancels / closes). During it the
    /// controller is the game's, except while the menu or a console dialog is up.
    private func inputBehaviour(_ view: some View) -> some View {
        view
            .padScope("stream", onBack: { if session.phase != .streaming { session.stop(); dismiss() } })
            .padKeyboard()
            .onAppear {
                PadNavigator.shared.onMenuChord = { if session.phase == .streaming { menuOpen.toggle() } }
                syncInputOwner()
            }
            .onDisappear {
                PadNavigator.shared.onMenuChord = nil
                PadNavigator.shared.suspended = false
                GamepadInput.shared.uiOwnsInput = false
            }
            .onChange(of: session.phase) { syncInputOwner() }
            .onChange(of: menuOpen) { syncInputOwner() }
            .onChange(of: session.dialog?.id) { syncInputOwner() }
    }

    private func settingsBehaviour(_ view: some View) -> some View {
        view
            .onChange(of: settings.quality) { session.applyQuality() }
            .onChange(of: settings.mouseKeyboard) { session.applyInputMode() }
            .onChange(of: settings.mouseAim) { session.applyInputMode() }
            .onChange(of: settings.controllerOnConsole) { session.applyInputMode() }
            .onChange(of: settings.scaling) { session.applySettings() }
            .onChange(of: settings.upscaler) { session.applySettings() }
            .onChange(of: settings.deband) { session.applySettings() }
            .onChange(of: settings.sharpness) { session.applySettings() }
            .onChange(of: settings.ambientBars) { session.applySettings() }
    }

    /// Apart from `settingsBehaviour`: one chain of all of them takes the compiler too long to type-check.
    private func pictureSettingsBehaviour(_ view: some View) -> some View {
        view
            .onChange(of: settings.spatialFill) { session.applySettings() }
            .onChange(of: settings.frameGeneration) { session.applySettings() }
            .onChange(of: settings.frameGenerationKeepAwake) { session.applySettings() }
            .onChange(of: settings.frameCounter) { session.applySettings() }
            .onChange(of: settings.spatialFillStyle) { session.applySettings() }
            .onChange(of: settings.spatialFillHUD) { session.applySettings() }
            .onChange(of: settings.spatialFillGeneratedHUD) { session.applySettings() }
            .onChange(of: settings.edrExpansion) { session.applySettings() }
            .onChange(of: settings.framePacing) { session.applySettings() }
            .onChange(of: settings.chromaUpsampling) { session.applySettings() }
            .onChange(of: settings.adaptiveSharpening) { session.applySettings() }
            .onChange(of: settings.protectFrameRate) { session.applySettings() }
            #if os(macOS)
            .onChange(of: settings.awdlOffWhileStreaming) { session.applyAWDLHold() }
            #endif
    }

    #if os(macOS)
    // No window toolbar: in full screen the system gives it an opaque strip that covers the top of the
    // picture. The controls float over the video instead (`floatingControls`).
    private func platformBehaviour(_ view: some View) -> some View {
        view
            .ignoresSafeArea()
            .background(WindowAccessor { launchLabelsReady = true })
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { n in
                if (n.object as? NSWindow) === StreamWindow.current { launchLabelsReady = true }
            }
            .task {
                // AppKit may decline the request without sending didEnterFullScreen.
                guard !launchLabelsReady, session.target.kind == .home else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                launchLabelsReady = true
            }
            .onAppear {
                autoHide.pointerCaptured = { [weak session] in session?.mouse.captured ?? false }
                autoHide.start()
            }
            .onDisappear { autoHide.stop() }
            .onChange(of: controlsShown) {
                autoHide.showWindowButtons(controlsShown)
                if !controlsShown, session.dialog == nil { autoHide.hideCursorIfIdle() }
            }
            .onChange(of: settings.controlsHideAfter) { autoHide.restartTimer() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { n in
                if (n.object as? NSWindow) === StreamWindow.current { isFullScreen = true; StreamWindow.current?.toolbar?.isVisible = false }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { n in
                if (n.object as? NSWindow) === StreamWindow.current { isFullScreen = false; launchLabelsReady = true }
            }
    }
    #else
    private func platformBehaviour(_ view: some View) -> some View {
        screenBehaviour(view)
            .onGeometryChange(for: Bool.self) { $0.size.width >= $0.size.height } action: { wide = $0 }
            .background(SceneOrientationReader { cameraOnRight = $0 == .landscapeLeft })
            // Taller than wide with the on-screen gamepad up: the picture goes to the top, the gamepad sits below it.
            .onChange(of: !wide && touchControls && !passive, initial: true) { _, top in session.renderer?.pictureAnchorY = top ? 0 : 0.5 }
            .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in
                controllerConnected = true
                touchControls = false
            }
            .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in
                controllerConnected = GamepadInput.anyConnected
                touchControls = settings.touchControls && !controllerConnected
            }
            .task(id: ControlsWait(reveals: reveals, idle: session.phase == .streaming && !menuOpen, touch: touchControls,
                                   stats: showStats, controller: controllerConnected, seconds: settings.controlsHideAfter)) {
                controlsRevealed = true
                guard session.phase == .streaming, !menuOpen, settings.controlsHideAfter > 0 else { return }
                try? await Task.sleep(for: .seconds(settings.controlsHideAfter))
                if !Task.isCancelled { controlsRevealed = false }
            }
    }

    /// What the wait before the buttons fade depends on. Any change brings them back and starts it again: a tap,
    /// the stream starting, the options closing, a button of the bar used, a controller coming or going.
    private struct ControlsWait: Equatable {
        var reveals: Int, idle: Bool, touch: Bool, stats: Bool, controller: Bool, seconds: Int
    }

    /// A tap on the picture brings the buttons back, or sends them away when they are up.
    private func pictureTapped() {
        guard session.phase == .streaming, !menuOpen else { return }
        if controlsRevealed, settings.controlsHideAfter > 0 { controlsRevealed = false } else { reveals += 1 }
    }

    private func screenBehaviour(_ view: some View) -> some View {
        view
            .statusBarHidden(true)
            .persistentSystemOverlays(.hidden)
            .onAppear { StreamScreen.enter() }
            // Ended or failed: the card may rotate, and the screen may dim and lock again.
            .onChange(of: session.phase.isTerminal) { _, over in if over { StreamScreen.leave() } }
            .onDisappear { StreamScreen.leave() }
    }
    #endif

    private func syncInputOwner() {
        let ui = menuOpen || session.dialog != nil
        GamepadInput.shared.uiOwnsInput = ui
        if ui || session.phase != .streaming { session.releaseKeyboardAndMouse() } else { session.mouse.autoCapture() }
        PadNavigator.shared.suspended = session.phase == .streaming && !ui
        if session.phase != .streaming, menuOpen { menuOpen = false }
    }

    /// The controller is paired to the console itself: nothing here is sent to the game. Reads the setting so
    /// the view follows it when it is changed from the stream menu.
    private var passive: Bool { settings.controllerOnConsole && session.sendsNoInput }

    private var streamMenu: StreamMenu {
        #if os(iOS)
        StreamMenu(target: session.target, session: session, isOpen: $menuOpen, showStats: $showStats, touchControls: $touchControls)
        #else
        StreamMenu(target: session.target, session: session, isOpen: $menuOpen, showStats: $showStats)
        #endif
    }

    /// A message from the console (e.g. "someone else wants to play").
    private func dialogCard(_ d: StreamSession.Dialog) -> some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 14) {
                Text(d.title).font(.title2.bold()).foregroundStyle(.white)
                Text(d.text).multilineTextAlignment(.center).foregroundStyle(Xbox.secondaryText).frame(maxWidth: 420)
                HStack(spacing: 12) {
                    ForEach(Array((d.buttons.isEmpty ? ["OK"] : d.buttons).enumerated()), id: \.offset) { i, b in
                        XboxButton(id: "dialog-\(i)", title: b, prominent: i == 0) { session.answerDialog(d, result: i) }
                    }
                }
            }
            .padding(28)
            .glassPanel(radius: 26)
            .padScope("stream-dialog", onBack: { session.answerDialog(d, result: d.buttons.count > 1 ? 1 : 0) })
        }
    }

    #if os(iOS)
    /// With a controller in hand the buttons go where iPhone Duo puts an app's controls: a column of symbols on the
    /// right-hand edge, Close first. With the on-screen gamepad up that edge belongs to the face buttons and the
    /// right stick, so they stay in the row at the top. A tall window keeps the row as well, as iPhone Duo keeps
    /// horizontal bars on its inner display in portrait.
    private var controlsOnSide: Bool { controllerConnected && (!touchControls || passive) && wide }

    /// The column, placed in the black bar beside the picture when there is one (a 16:9 picture on a wider phone),
    /// so it doesn't sit on the picture's edge.
    private var sideControls: some View {
        GeometryReader { g in
            let width: CGFloat = 40
            VStack(spacing: 20) { streamControls }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .fixedSize()
                .focusable(false)
                .foregroundStyle(.white)
                .font(.system(size: 17))
                .frame(width: width)
                .padding(.vertical, 16)
                .streamControlsGlass()
                .environment(\.colorScheme, .dark)
                .opacity(controlsShown ? 1 : 0)
                .allowsHitTesting(controlsShown)
                .animation(.easeInOut(duration: 0.35), value: controlsShown)
                .position(x: sideColumnCentre(in: g.size, trailingInset: g.safeAreaInsets.trailing, width: width), y: g.size.height / 2)
        }
        .ignoresSafeArea()
        // The column is tied to the hardware, so it stays on the right in right-to-left languages too.
        .environment(\.layoutDirection, .leftToRight)
    }

    /// `size` is the whole screen. Returns the x of the column's centre.
    private func sideColumnCentre(in size: CGSize, trailingInset: CGFloat, width: CGFloat) -> CGFloat {
        let aspect = session.decodedSize.map { CGFloat($0.0) / CGFloat(max($0.1, 1)) } ?? 16.0 / 9
        // Spatial Fill covers the whole width of a screen wider than the picture.
        let picture = (settings.scaling == .fit && settings.spatialFill == .off) || settings.spatialFill.isGenerated ? min(size.width, size.height * aspect) : size.width
        let bar = (size.width - picture) / 2
        // No bar to speak of (the picture fills the width): inside the safe area, over the picture's edge.
        guard bar >= 24 else { return size.width - trailingInset - 6 - width / 2 }
        // Free strip of the bar: from just past the picture to the screen edge, less the Dynamic Island when the
        // top of the phone is on this side (a phone with one has a wide side inset in landscape).
        let islandHere = cameraOnRight && trailingInset >= 40
        let left = size.width - bar + 4, right = size.width - (islandHere ? 50 : 10)
        // Centred in the strip; where the strip is narrower than the column, against its outer end.
        return right - left >= width ? (left + right) / 2 : right - width / 2
    }
    #endif

    private var streamControls: StreamControls {
        #if os(iOS)
        StreamControls(session: session, showStats: $showStats, menuOpen: $menuOpen, touchControls: $touchControls, passive: passive, closeFirst: controlsOnSide)
        #else
        StreamControls(session: session, showStats: $showStats, menuOpen: $menuOpen, passive: passive)
        #endif
    }

    var floatingControls: some View {
        HStack(spacing: 14) { streamControls }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .focusable(false)
            .foregroundStyle(.white)
            #if os(macOS)
            .font(.system(size: 15))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .streamControlsGlass()
            .environment(\.colorScheme, .dark)
            .onHover { autoHide.hovering = $0 }
            .opacity(controlsShown ? 1 : 0)
            .allowsHitTesting(controlsShown)
            .animation(.easeInOut(duration: 0.35), value: controlsShown)
            .padding(10)
            // Windowed, the traffic lights sit in this corner (hidden title bar); start to their right.
            .padding(.leading, isFullScreen ? 0 : 70)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            #else
            // Top centre: between the bumpers of the on-screen gamepad, away from the Dynamic Island.
            .font(.system(size: 17))
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .streamControlsGlass()
            .environment(\.colorScheme, .dark)
            .opacity(controlsShown ? 1 : 0)
            .allowsHitTesting(controlsShown)
            .animation(.easeInOut(duration: 0.35), value: controlsShown)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            #endif
    }

    #if os(macOS)
    /// The bar is there until the stream runs, while the options are open, and for a while after the mouse moved.
    private var controlsShown: Bool { autoHide.visible || menuOpen || session.phase != .streaming }
    private let overlayTop: CGFloat = 44, overlayFont: CGFloat = 11
    #else
    /// The buttons are there until the stream runs, while the options are open, and for a while after a tap.
    private var controlsShown: Bool { controlsRevealed || menuOpen || session.phase != .streaming }
    private let overlayTop: CGFloat = 40, overlayFont: CGFloat = 9
    #endif

    @ViewBuilder var statusOverlay: some View {
        switch session.phase {
        case .streaming: EmptyView()
        case .starting: StatusCard(title: session.target.name, detail: "Starting…", spinner: true) { cancelButton }
        case .provisioning(let s), .connecting(let s), .queued(let s):
            StatusCard(title: session.target.name, detail: s, spinner: true) { cancelButton }
        case .ended(_, byConsole: true):
            Color.clear.onAppear { dismiss() }
        case .ended(let s, byConsole: false):
            StatusCard(title: "Stream ended", detail: s, spinner: false) { XboxButton(id: "stream-close", title: "Close") { dismiss() } }
        case .failed(let s):
            StatusCard(title: "Couldn't stream", detail: s, spinner: false) { XboxButton(id: "stream-close", title: "Close") { dismiss() } }
        }
    }

    private var cancelButton: some View {
        VStack(spacing: 10) {
            XboxButton(id: "stream-cancel", title: "Cancel", prominent: false) { session.stop(); dismiss() }
            if PadNavigator.shared.padConnected {
                HStack(spacing: 6) {
                    PadGlyph(kind: .holdMenu)
                    Text("opens the menu during the stream").font(.footnote).foregroundStyle(Xbox.secondaryText)
                }
            }
        }
    }

    var diagnosticsOverlay: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("DIAGNOSTICS").bold()
            ForEach(Array(session.diagnosticsLines.enumerated()), id: \.offset) { Text($0.element) }
        }
        .font(.system(size: overlayFont, design: .monospaced))
        .foregroundStyle(.yellow)
        .padding(8)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
        .padding(12)
        .padding(.top, overlayTop)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .allowsHitTesting(false)
    }

    /// The game's own frames a second and, with frame generation on, those shown. Asks the renderer twice a second.
    var frameCounterOverlay: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let r = session.renderer?.frameCounter.reading(at: CACurrentMediaTime()) ?? (real: 0, shown: 0)
            VStack(alignment: .trailing, spacing: 1) {
                Text("real \(r.real)")
                if settings.frameGeneration != .off { Text("real + generated \(r.shown)") }
            }
            .font(.system(size: overlayFont, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 5))
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .allowsHitTesting(false)
    }

    var statsOverlay: some View {
        let s = session.stats
        return VStack(alignment: .leading, spacing: 2) {
            Text("\(s.resolution) @ \(Int(s.fps)) fps  \(s.codec)")
            Text(String(format: "%.1f Mbps  RTT %@  jitter %.1f ms  lost %d", s.bitrateMbps, s.rttMs.map { String(format: "%.0f ms", $0) } ?? "-", s.jitterMs, s.packetsLost))
            if let d = s.decodeMs { Text(String(format: "decode %.1f ms", d)) }
            Text("path: \(s.path)")
            Text("server video: \(s.serverSize ?? "-")  requested: \(settings.requestedSize.width)x\(settings.requestedSize.height)")
            Text("upscale: \(s.upscale)  [\(settings.scaling.rawValue)]")
            if settings.spatialFill.isSmart || settings.spatialFill.isGenerated || (settings.spatialFill == .panoramic && settings.spatialFillHUD) { Text("spatial fill: \(session.renderer?.spatialFillStatus ?? "-")") }
            if settings.frameGeneration != .off { Text("frame generation: \(session.renderer?.frameGenerationStatus ?? "-")") }
            if let note = s.frameRateNote { Text("protect frame rate: \(note)").foregroundStyle(.orange) }
            if let note = s.sharpenNote { Text("adaptive: \(note)") }
            Text("render cost: \(session.renderer?.timingSummary ?? "-")")
            Text("pacing: \(session.renderer?.pacingSummary ?? "-")")
            Text(s.freezeLine).foregroundStyle(s.freezeIsRecent ? .orange : .white)
            Text("controllers: \(GamepadInput.shared.controllerNames.joined(separator: ", ").isEmpty ? "keyboard" : GamepadInput.shared.controllerNames.joined(separator: ", "))")
        }
        .font(.system(size: overlayFont, design: .monospaced))
        .foregroundStyle(.white)
        .padding(8)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
        .padding(12)
        .padding(.top, overlayTop)   // clear the controls
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

extension View {
    /// Backing of the floating stream controls: Liquid Glass on iOS / macOS 26 and later, the frosted blur before that.
    @ViewBuilder func streamControlsGlass() -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            glassEffect(.regular.interactive(), in: .capsule)
        } else {
            background(.ultraThinMaterial, in: Capsule())
        }
    }
}

/// The stream's floating buttons.
///
/// A view of its own that doesn't observe the session, so the once-a-second stats redraw of `StreamView` leaves it alone.
struct StreamControls: View {
    let session: StreamSession
    @Binding var showStats: Bool
    @Binding var menuOpen: Bool
    #if os(iOS)
    @Binding var touchControls: Bool
    #endif
    /// The controller is paired to the console itself: the buttons that send input to the game are left out.
    var passive = false
    /// Disconnect leads instead of trailing (the vertical column, where Close belongs at the top).
    var closeFirst = false
    @Environment(\.dismiss) private var dismiss

    private var disconnect: some View {
        Button("Disconnect", systemImage: "xmark.circle") { byHand("Disconnect") { session.stop(); dismiss() } }
    }

    var body: some View {
        if closeFirst { disconnect }
        #if os(macOS)
        Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") { StreamWindow.current?.toggleFullScreen(nil) }
            .help("Toggle full screen (⌃⌘F)")
        #else
        if !passive {
            Button("On-screen controls", systemImage: touchControls ? "gamecontroller.fill" : "gamecontroller") { byHand("On-screen controls") { touchControls.toggle() } }
        }
        #endif
        if !passive {
            Button("Guide", systemImage: "xbox.logo") { byHand("Guide") { session.sendGuideButton() } }.help("Press the Xbox button")
        }
        Button("Stats", systemImage: "chart.bar") { byHand("Stats") { showStats.toggle() } }.help("Toggle stats overlay")
        Button("Options", systemImage: "slider.horizontal.3") { byHand("Options") { menuOpen.toggle() } }.help("Stream options")
        if !closeFirst { disconnect }
    }
}

/// Options panel over the stream. Works by touch, mouse and controller
/// (D-pad to move, A / left / right to change, B to close). Doesn't observe the session, for the same reason as `StreamControls`.
struct StreamMenu: View {
    let target: StreamTarget
    let session: StreamSession?
    @Binding var isOpen: Bool
    @Binding var showStats: Bool
    #if os(iOS)
    @Binding var touchControls: Bool
    #endif
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    private var passive: Bool { settings.controllerOnConsole && target.kind == .home }
    @State private var captureLabel = "Capture test frame"

    /// Saves the next decoded frame for the Spatial Fill harness; the row says where it went.
    private func captureTestFrame() {
        guard let renderer = session?.renderer else { return }
        captureLabel = "Capturing…"
        renderer.captureTestFrame(into: AppSettings.spatialFillFramesURL) { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let url): captureLabel = "Saved \(url.lastPathComponent)"
                case .failure: captureLabel = "Capture failed (see the log)"
                }
            }
        }
    }

    private enum Page: String, CaseIterable {
        case video = "Video", motion = "Motion", input = "Input", session = "Session"
    }

    @State private var page: Page = .video
    @ObservedObject private var nav = PadNavigator.shared
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.dynamicTypeSize) private var typeSize
    private var demo: Bool { session == nil }

    private func changePage(_ step: Int) {
        let pages = Page.allCases
        let index = pages.firstIndex(of: page) ?? 0
        page = pages[(index + step + pages.count) % pages.count]
    }

    var body: some View {
        GeometryReader { proxy in
            let short = proxy.size.height < 500
            let inset: CGFloat = short || proxy.size.width < 380 ? 8 : 16
            let panel = RoundedRectangle(cornerRadius: 28, style: .continuous)
            ZStack(alignment: .trailing) {
                Color.black.opacity(0.22).ignoresSafeArea()
                    .onTapGesture { isOpen = false }
                    .accessibilityHidden(true)
                VStack(spacing: 0) {
                    header(compact: short || proxy.size.width < 380)
                    categories(narrow: proxy.size.width < 365)
                        .padding(.horizontal, 18)
                        .padding(.bottom, short ? 8 : 14)
                    Divider().opacity(0.4)
                    PadScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            switch page {
                            case .video: video
                            case .motion: motion
                            case .input: input
                            case .session: actions
                            }
                        }
                        .padding(18)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .id(page)
                    if nav.padConnected && !short {
                        Divider().opacity(0.4)
                        PadHints(hints: [(.lb, ""), (.rb, "Tabs"), (.a, "Change"), (.b, "Back")])
                            .padding(.top, 10)
                    }
                }
                .frame(maxWidth: 402, maxHeight: 710)
                .foregroundStyle(.white)
                .labeledContentStyle(StreamRowStyle())
                .background(Color(white: 0.065).opacity(opaque ? 1 : 0.58), in: panel)
                .clipShape(panel)
                .glassPanel(radius: 28)
                .overlay(panel.strokeBorder(.white.opacity(0.12)).allowsHitTesting(false))
                .shadow(color: .black.opacity(0.3), radius: 22, y: 8)
                .padding(inset)
                .tint(Xbox.brightGreen)
                .environment(\.colorScheme, .dark)
                .padScope("stream-menu", onBack: { isOpen = false }, onTab: changePage)
            }
        }
        .transition(.opacity)
    }

    private func header(compact: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: target.kind == .home ? "xbox.logo" : "cloud.fill")
                .font(.system(size: compact ? 19 : 23))
                .foregroundStyle(.white)
                .frame(width: compact ? 34 : 42, height: compact ? 34 : 42)
                .background(Xbox.accent.gradient, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(target.name).font(.title3.bold()).lineLimit(1)
                if !compact {
                    Text(demo ? "Demo" : target.kind == .home ? "Remote Play" : "Cloud Gaming")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Button {
                byHand("Resume") { nav.pointerUsed(); isOpen = false }
            } label: {
                Label(demo ? "Done" : "Resume", systemImage: demo ? "checkmark" : "play.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.headline)
                    .lineLimit(1)
            }
            .controlSize(.large)
            .buttonBorderShape(.capsule)
            .glassButton(prominent: true)
            .tint(Xbox.accent)
            .layoutPriority(1)
            .xboxFocus(nav.isFocused("menu-resume"), corner: 24, scale: 1)
            .padFocusable("menu-resume") { isOpen = false }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, compact ? 10 : 18)
    }

    private func categories(narrow: Bool) -> some View {
        let picker = Picker("Stream settings", selection: $page.byHand("Stream settings")) {
            ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.labelsHidden()
        return Group {
            if narrow || typeSize.isAccessibilitySize {
                picker.pickerStyle(.menu)
            } else {
                picker.pickerStyle(.segmented)
            }
        }
        .controlSize(.large)
        .tint(.white)
        .xboxFocus(nav.isFocused("menu-tabs"), scale: 1)
        .padFocusable("menu-tabs", priority: 1, adjust: changePage) { changePage(1) }
    }

    @ViewBuilder private var video: some View {
        StreamSection("Display", icon: "display") {
            XboxChoiceRow(id: "menu-quality", title: target.kind == .home ? "Quality" : "Quality (next session)",
                          options: StreamQuality.allCases, label: \.label, selection: $settings.quality)
            XboxChoiceRow(id: "menu-scaling", title: "Scaling", options: ScalingMode.allCases,
                          label: { $0.rawValue.capitalized }, selection: $settings.scaling)
            if settings.scaling == .fit || settings.spatialFill.isGenerated {
                XboxToggleRow(id: "menu-ambient", title: "Ambient bars", isOn: $settings.ambientBars)
            }
        }
        StreamSection("Picture", icon: "slider.horizontal.3") {
            XboxChoiceRow(id: "menu-upscaler", title: "Upscaler", options: Upscaler.allCases,
                          label: { $0 == .videoToolbox ? "VT ML + MetalFX" : $0.label }, selection: $settings.upscaler)
            StreamSlider(id: "menu-sharpness", title: "Sharpening", range: 0...10, value: $settings.sharpness)
            XboxToggleRow(id: "menu-deband", title: "Debanding", isOn: $settings.deband)
            XboxChoiceRow(id: "menu-edr", title: "HDR highlights", options: EDRExpansion.allCases,
                          label: { $0.rawValue.capitalized }, selection: $settings.edrExpansion)
        }
        StreamSection("Spatial Fill · Experimental", icon: "rectangle.expand.vertical") {
            XboxChoiceRow(id: "menu-spatialfill", title: "Mode", options: SpatialFillMode.allCases,
                          label: spatialLabel, selection: $settings.spatialFill)
            if settings.spatialFill.isSmart {
                XboxChoiceRow(id: "menu-spatialfill-style", title: "Style", options: SpatialFillStyle.allCases,
                              label: { $0.rawValue.capitalized }, selection: $settings.spatialFillStyle)
            }
            if settings.spatialFill.isSmart || settings.spatialFill == .panoramic {
                XboxToggleRow(id: "menu-spatialfill-hud", title: "Preserve HUD shape", isOn: $settings.spatialFillHUD)
            }
            if settings.spatialFill.isGenerated {
                XboxToggleRow(id: "menu-spatialfill-hud", title: "Exclude HUD from bars", isOn: $settings.spatialFillGeneratedHUD)
            }
            if settings.spatialFillCapture && !demo {
                XboxRow(id: "menu-capture", title: captureLabel, action: captureTestFrame) { Image(systemName: "camera") }
            }
        }
    }

    private func spatialLabel(_ mode: SpatialFillMode) -> String {
        switch mode {
        case .off: "Off"
        case .panoramic: "Panoramic"
        case .smart: "Smart"
        case .smartAlt: "Smart (alternate)"
        case .generated: "Generated"
        case .generatedFine: "Generated (fine)"
        case .generated2: "Generated (tiled)"
        }
    }

    @ViewBuilder private var motion: some View {
        StreamSection("Frame generation · Experimental", icon: "square.stack.3d.up") {
            XboxChoiceRow(id: "menu-framegen", title: "Mode", options: FrameGeneration.allCases,
                          label: { $0.rawValue.capitalized }, selection: $settings.frameGeneration)
        }
        Text(settings.frameGeneration == .off ? "Generate intermediate frames to smooth 30 fps games up to 60 fps." : settings.frameGeneration.label)
            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.top, -10)
        StreamSection("Frame timing", icon: "waveform.path.ecg") {
            XboxToggleRow(id: "menu-pacing", title: "Even out frame timing", disabled: settings.frameGeneration != .off, isOn: $settings.framePacing)
            XboxToggleRow(id: "menu-framecounter", title: "Frame rate counter", isOn: $settings.frameCounter)
        }
        if settings.frameGeneration != .off {
            Text("Turn off frame generation to adjust frame timing.")
                .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.top, -10)
        }
    }

    @ViewBuilder private var input: some View {
        StreamSection("Controls", icon: "gamecontroller") {
            if target.kind == .home {
                XboxToggleRow(id: "menu-onconsole", title: "Controller paired to Xbox", isOn: $settings.controllerOnConsole)
            }
            #if os(iOS)
            XboxToggleRow(id: "menu-touch", title: "On-screen controls", disabled: passive, isOn: $touchControls)
            #endif
            if !passive {
                XboxChoiceRow(id: "menu-kbm", title: "Keyboard & mouse", options: KeyboardMouseMode.allCases,
                              label: inputLabel, selection: $settings.keyboardMouse)
            }
        }
        Text(passive ? "Input goes directly to your Xbox." : settings.keyboardMouse.label)
            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.top, -10)
        if !passive, settings.keyboardMouse == .mouseAim {
            StreamSection("Mouse aim", icon: "computermouse") {
                StreamSlider(id: "menu-mouseaim-sens", title: "Sensitivity", range: 1...10, value: $settings.mouseAimSensitivity)
                XboxChoiceRow(id: "menu-mouseaim-curve", title: "Fine movement", options: [0, 1, 2],
                              label: { ["Linear", "Boosted", "Strong"][$0] }, selection: $settings.mouseAimCurve)
                XboxChoiceRow(id: "menu-mouseaim-vertical", title: "Vertical speed", options: [50, 75, 100, 125, 150, 175, 200],
                              label: { "\($0)%" }, selection: $settings.mouseAimVertical)
                XboxChoiceRow(id: "menu-mouseaim-aiming", title: "Speed while aiming", options: [50, 60, 70, 80, 90, 100, 125, 150],
                              label: { "\($0)%" }, selection: $settings.mouseAimAiming)
            }
        }
    }

    private func inputLabel(_ mode: KeyboardMouseMode) -> String {
        switch mode {
        case .off: "Off"
        case .gamepad: "Controller"
        case .mouseAim: "Mouse aim"
        case .native: "Native"
        }
    }

    @ViewBuilder private var actions: some View {
        if let session {
            StreamMetrics(session: session)
        } else {
            Text("Demo preview. Live statistics and console actions are available during a stream.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
        StreamSection("Stream", icon: "antenna.radiowaves.left.and.right") {
            XboxToggleRow(id: "menu-stats", title: "Stats overlay", isOn: $showStats)
            if let session {
                XboxRow(id: "menu-keyframe", title: "Request keyframe", action: { session.requestKeyframe() }) {
                    Image(systemName: "arrow.clockwise")
                }
                if !passive {
                    XboxRow(id: "menu-guide", title: "Open Xbox guide", action: { isOpen = false; session.sendGuideButton() }) {
                        Image(systemName: "xbox.logo")
                    }
                }
            }
        }
        if let session {
            PadButton(id: "menu-disconnect", scale: 1, action: { session.stop(); dismiss() }) { _ in
                Label("Disconnect", systemImage: "power")
                    .font(.headline)
                    .foregroundStyle(Color(red: 1, green: 0.5, blue: 0.48))
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 15))
            }
        }
    }
}

/// Only this summary observes the once-a-second stats updates.
private struct StreamMetrics: View {
    @ObservedObject var session: StreamSession

    var body: some View {
        let stats = session.stats
        HStack(spacing: 0) {
            metric("FPS", stats.fps.formatted(.number.precision(.fractionLength(0))))
            Divider()
            metric("Mbps", stats.bitrateMbps.formatted(.number.precision(.fractionLength(1))))
            Divider()
            metric("RTT (ms)", stats.rttMs?.formatted(.number.precision(.fractionLength(0))) ?? "–")
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 16)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
    }

    private func metric(_ unit: String, _ reading: String) -> some View {
        VStack(spacing: 4) {
            Text(reading).font(.title2.bold()).monospacedDigit()
            Text(unit).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

private struct StreamRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                configuration.label
                Spacer(minLength: 10)
                configuration.content
            }
            VStack(alignment: .leading, spacing: 6) {
                configuration.label
                configuration.content
            }
            .padding(.vertical, 8)
        }
        .tint(.white)
    }
}

private struct StreamSection<Content: View>: View {
    let title: String
    let icon: String
    let content: Content

    init(_ title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: icon).frame(width: 17)
                Text(title)
            }
                .foregroundStyle(.white.opacity(0.8))
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 5)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { Divider().opacity(0.4) }
                        row.frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                    }
                }
            }
            .padding(.horizontal, 14)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }
}

private struct StreamSlider: View {
    let id: String
    let title: String
    let range: ClosedRange<Int>
    @Binding var value: Int
    @ObservedObject private var nav = PadNavigator.shared

    private func step(_ delta: Int) {
        value = min(range.upperBound, max(range.lowerBound, value + delta))
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                Text(title)
                slider.frame(minWidth: 80)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                slider
            }
            .padding(.vertical, 8)
        }
        .xboxFocus(nav.isFocused(id), scale: 1)
        .padFocusable(id, adjust: step) { value = value == range.upperBound ? range.lowerBound : value + 1 }
    }

    private var slider: some View {
        HStack(spacing: 12) {
            Slider(value: Binding(get: { Double(value) }, set: { value = Int($0.rounded()) }),
                   in: Double(range.lowerBound)...Double(range.upperBound), step: 1) {
                Text(title)
            }
            .labelsHidden()
            Text("\(value)").monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 20)
        }
    }
}

/// The session enters streaming only after the first real picture is ready behind this cover.
private struct RemotePlayLaunch: View {
    let name: String
    let phase: StreamSession.Phase
    let labelsReady: Bool
    let cancel: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var caption: String {
        switch phase {
        case .starting: return "Preparing Remote Play…"
        case .provisioning(let text), .queued(let text): return text
        case .connecting: return "Connecting to your Xbox…"
        default: return ""
        }
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let compact = size.height < 500
            let radius = max(1, min(79, size.width * 0.185, size.height * 0.12))
            let centre = CGPoint(x: size.width / 2, y: size.height * 0.45 - (compact ? 30 : 43))
            ZStack {
                if phase != .streaming {
                    mark(diameter: radius * 2)
                        .foregroundStyle(.white)
                        .transition(.modifier(
                            active: Reveal(progress: 1, centre: centre, radius: radius, reduced: reduceMotion),
                            identity: Reveal(progress: 0, centre: centre, radius: radius, reduced: reduceMotion)
                        ))
                    VStack(spacing: 6) {
                        Text(name)
                            .font(.system(size: compact ? 22 : 28, weight: .semibold, design: .rounded))
                            .lineLimit(1).minimumScaleFactor(0.55)
                        Text(caption)
                            .font(.system(size: compact ? 14 : 16))
                            .foregroundStyle(.white.opacity(0.72))
                            .contentTransition(.opacity)
                            // A status update can coincide with macOS resizing the window.
                            // Keep the fade local to the text, never its screen position.
                            .animation(nil, value: size)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: caption)
                            .frame(maxWidth: .infinity)
                    }
                    .geometryGroup()
                    .opacity(labelsReady ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: labelsReady)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .position(x: centre.x, y: centre.y + radius + (compact ? 36 : 55))
                    .zIndex(1)
                    .transition(.opacity.animation(.easeOut(duration: 0.16)))

                    XboxButton(id: "stream-cancel", title: "Cancel", prominent: false, action: cancel)
                        .padding(.bottom, min(48, size.height * 0.06))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .zIndex(1)
                        .transition(.opacity.animation(.easeOut(duration: 0.16)))
                }
            }
            .frame(width: size.width, height: size.height)
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .allowsHitTesting(phase != .streaming)
        .accessibilityHidden(phase == .streaming)
        .animation(reduceMotion ? .easeInOut(duration: 0.18) : .linear(duration: 1.05), value: phase == .streaming)
    }

    /// The same clock drives the emblem's contraction and the opening in the cover.
    /// Only the cover is shaded. The video already running underneath stays at native scale.
    private struct Reveal: ViewModifier, Animatable {
        var progress: Double
        let centre: CGPoint
        let radius: CGFloat
        let reduced: Bool
        var animatableData: Double {
            get { progress }
            set { progress = newValue }
        }

        func body(content: Content) -> some View {
            GeometryReader { geo in
                let size = geo.size
                let reach = hypot(max(centre.x, size.width - centre.x), max(centre.y, size.height - centre.y))
                let t = reduced ? 0 : progress
                let pull = smoothstep(t / 0.17)
                let burst = smoothstep((t - 0.145) / 0.16)
                RadialGradient(colors: [Color(red: 0.02, green: 0.27, blue: 0.16),
                                        Color(red: 0.01, green: 0.095, blue: 0.075),
                                        Color(red: 0.008, green: 0.02, blue: 0.025)],
                               center: UnitPoint(x: 0.5, y: 0.4), startRadius: 0,
                               endRadius: max(size.width * 0.45, size.height * 0.62))
                    .colorEffect(ShaderLibrary.remotePlayReveal(.float2(centre), .float(radius),
                                                                .float(reach), .float(t)), isEnabled: !reduced)
                content
                    .scaleEffect(1 - 0.26 * pull + 0.68 * burst)
                    .opacity(1 - burst)
                    .position(centre)
            }
            .opacity(reduced ? 1 - progress : 1)
        }

        private func smoothstep(_ value: Double) -> Double {
            let x = min(1, max(0, value))
            return x * x * (3 - 2 * x)
        }
    }

    private func mark(diameter: CGFloat) -> some View {
        let mint = Color(red: 0.36, green: 1, blue: 0.65)
        return ZStack {
            Circle().stroke(mint.opacity(0.14), lineWidth: 1.5)
            TimelineView(.animation(paused: reduceMotion)) { tick in
                let cycle = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.4) / 2.4
                Circle()
                    .stroke(AngularGradient(colors: [.clear, .clear, mint.opacity(0.45), mint, .white, .clear],
                                            center: .center), lineWidth: 2)
                    .rotationEffect(.degrees(reduceMotion ? 0 : cycle * 360))
                    .shadow(color: mint.opacity(0.68), radius: 5)
            }
            Image(systemName: "xbox.logo")
                .resizable().scaledToFit()
                .frame(width: diameter * 0.59, height: diameter * 0.59)
                .shadow(color: mint.opacity(0.45), radius: diameter * 0.13)
        }
        .frame(width: diameter, height: diameter)
        .accessibilityHidden(true)
    }
}

struct StatusCard<Actions: View>: View {
    let title: String
    let detail: String
    let spinner: Bool
    @ViewBuilder var actions: () -> Actions

    init(title: String, detail: String, spinner: Bool, @ViewBuilder actions: @escaping () -> Actions = { EmptyView() }) {
        self.title = title; self.detail = detail; self.spinner = spinner; self.actions = actions
    }

    var body: some View {
        VStack(spacing: 14) {
            if spinner { ProgressView().controlSize(.large) }
            Text(title).font(.title2.bold()).foregroundStyle(.white)
            Text(detail).multilineTextAlignment(.center).foregroundStyle(Xbox.secondaryText).frame(maxWidth: 420)
            actions()
        }
        .padding(28)
        .glassPanel(radius: 26)
    }
}

#if os(iOS)
/// MTKView host for the Metal renderer.
struct MetalVideoView: UIViewRepresentable {
    let renderer: MetalVideoRenderer
    func makeUIView(context: Context) -> MTKView {
        let v = MTKView()
        renderer.configure(v)
        return v
    }
    func updateUIView(_ view: MTKView, context: Context) {}
}
#else
/// MTKView host for the Metal renderer.
struct MetalVideoView: NSViewRepresentable {
    let renderer: MetalVideoRenderer
    /// A click on the picture (mouse-and-keyboard mode captures the pointer with it).
    var onClick: () -> Void = {}
    func makeNSView(context: Context) -> MTKView {
        let v = StreamMTKView()
        v.onClick = onClick
        renderer.configure(v)
        return v
    }
    func updateNSView(_ nsView: MTKView, context: Context) { (nsView as? StreamMTKView)?.onClick = onClick }
}

final class StreamMTKView: MTKView {
    var onClick: () -> Void = {}
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) { onClick() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
}

/// Monotonic deadline for the stream controls: moving the pointer extends it without creating a new timer.
struct StreamControlsIdleDeadline {
    private var lastActivity: TimeInterval = 0

    mutating func noteActivity(at now: TimeInterval) { lastActivity = now }

    func remaining(at now: TimeInterval, delay: TimeInterval) -> TimeInterval? {
        guard delay > 0 else { return nil }
        return max(0, lastActivity + delay - now)
    }
}

/// Fades the controls over the stream out when the mouse hasn't moved for a while (the "Hide the controls over
/// the stream" setting) and brings them back when it moves. A pointer the game has captured doesn't count:
/// there the mouse is the game's.
final class ControlsAutoHide: ObservableObject {
    @Published private(set) var visible = true
    /// The pointer is on the bar: it stays.
    var hovering = false { didSet { if hovering != oldValue { activity() } } }
    var pointerCaptured: () -> Bool = { false }
    private var monitor: Any?
    private var pending: DispatchWorkItem?
    private var idle = StreamControlsIdleDeadline()

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]) { [weak self] event in
            if let self, event.window === StreamWindow.current, !self.pointerCaptured(), event.deltaX != 0 || event.deltaY != 0 {
                self.activity()
            }
            return event
        }
        activity()
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        pending?.cancel()
        pending = nil
        showWindowButtons(true)
    }

    /// The close, minimise and zoom buttons of a windowed stream go with the bar.
    func showWindowButtons(_ shown: Bool) {
        StreamWindow.current?.standardWindowButton(.closeButton)?.superview?.animator().alphaValue = shown ? 1 : 0
    }

    /// Hide only once after the controls fade, never on every mouse-moved event. macOS reveals it on the next
    /// movement. Don't touch the cursor when it is captured by the game or belongs to another window.
    func hideCursorIfIdle() {
        guard !pointerCaptured(), !hovering, NSApp.isActive, let window = StreamWindow.current,
              window.isKeyWindow, window.frame.contains(NSEvent.mouseLocation) else { return }
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    private func show() { if !visible { visible = true } }

    func activity() {
        show()
        idle.noteActivity(at: ProcessInfo.processInfo.systemUptime)
        schedule()
    }

    func restartTimer() {
        pending?.cancel()
        pending = nil
        activity()
    }

    private func schedule() {
        // A high-polling-rate mouse can deliver hundreds of events per second. Keep just one scheduled job:
        // when it fires, check the latest deadline and wait again only if the pointer has moved meanwhile.
        guard monitor != nil, pending == nil, !hovering,
              let remaining = idle.remaining(at: ProcessInfo.processInfo.systemUptime,
                                             delay: Double(AppSettings.shared.controlsHideAfter)) else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            guard self.monitor != nil, !self.hovering,
                  let remaining = self.idle.remaining(at: ProcessInfo.processInfo.systemUptime,
                                                      delay: Double(AppSettings.shared.controlsHideAfter)) else { return }
            if remaining > 0 { self.schedule() } else if self.visible { self.visible = false }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
    }
}

/// Registers the hosting window as the stream window (for keyboard capture) and sets a 16:9 content aspect.
struct WindowAccessor: NSViewRepresentable {
    let onWindowReady: () -> Void
    /// Configures the window once the view is actually in one (it often isn't yet on the next runloop turn).
    final class Probe: NSView {
        var onWindowReady: (() -> Void)?
        private var configured = false
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window, !configured else { return }
            configured = true
            StreamWindow.current = w
            w.collectionBehavior.insert(.fullScreenPrimary)
            w.backgroundColor = .black
            w.titlebarAppearsTransparent = true
            w.titlebarSeparatorStyle = .none
            DispatchQueue.main.async {
                if AppSettings.shared.startFullscreen, !w.styleMask.contains(.fullScreen) {
                    w.toggleFullScreen(nil)
                } else {
                    self.onWindowReady?()
                }
            }
        }
    }
    func makeNSView(context: Context) -> NSView {
        let probe = Probe()
        probe.onWindowReady = onWindowReady
        return probe
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
#endif
