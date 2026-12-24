#if os(iOS)
import SwiftUI
import UIKit

/// Everything the phone needs while it is a controller, for as long as the screen is up.
@MainActor
private final class PhonePad: ObservableObject {
    let link = PadLink()
    let haptics = PadHaptics()
    let composer = PadComposer()
    let surface: PhonePadSurface

    init() {
        surface = PhonePadSurface(composer: composer, haptics: haptics)
        let link = link, haptics = haptics
        composer.onFrame = { link.send($0) }
        link.onRumble = { haptics.play($0) }
    }

    func start() { link.setFirst(AppSettings.shared.padFirst); link.start(); haptics.start(); composer.configure() }

    func stop() {
        surface.saveDrift()
        surface.releaseAll()
        composer.stop()
        link.stop()
        haptics.stop()
    }
}

/// "Use as a controller": pick a Mac, then the phone is one of its controllers.
struct PhonePadScreen: View {
    /// `--phone-pad` opens it at launch, `--phone-pad-surface` with the controller showing before there is a Mac.
    static var requested: Bool { CommandLine.arguments.contains { $0.hasPrefix("--phone-pad") } }
    private static let surfaceOnly = CommandLine.arguments.contains("--phone-pad-surface")

    @StateObject private var pad = PhonePad()
    var body: some View { Content(pad: pad, link: pad.link) }

    private struct Content: View {
        let pad: PhonePad
        @ObservedObject var link: PadLink
        @ObservedObject private var settings = AppSettings.shared
        @Environment(\.dismiss) private var dismiss
        @Environment(\.scenePhase) private var scenePhase
        @State private var options = false
        @State private var gyroPaused = false

        var body: some View {
            ZStack {
                Color.black.ignoresSafeArea()
                switch link.state {
                case .playing: controller(nil)
                case .reconnecting(let mac): controller("Looking for \(mac)…")
                default:
                    if PhonePadScreen.surfaceOnly { controller("Not connected") } else { finder }
                }
            }
            .preferredColorScheme(.dark)
            .statusBarHidden(true)
            .persistentSystemOverlays(.hidden)
            // A thumb near an edge is playing, not opening Control Center.
            .defersSystemGestures(on: .all)
            .background(SceneOrientationReader { pad.composer.setOrientation($0) })
            .onAppear { StreamScreen.enter(); pad.start() }
            .onDisappear { pad.stop(); StreamScreen.leave() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { pad.haptics.start() } else { pad.surface.releaseAll() }
            }
            .onChange(of: options) { _, open in
                pad.surface.releaseAll()
                pad.composer.setPaused(open || gyroPaused)
            }
            .sheet(isPresented: $options) { PhonePadOptions(pad: pad, mac: macName) { link.disconnect(); options = false } }
        }

        private var macName: String? {
            switch link.state {
            case .playing(let m), .reconnecting(let m): m
            default: nil
            }
        }

        // MARK: Playing
        private func controller(_ trouble: String?) -> some View {
            ZStack {
                Surface(view: pad.surface).ignoresSafeArea()
                VStack(spacing: 10) {
                    status(trouble)
                    HStack(spacing: 10) {
                        if settings.padGyro != .off {
                            round(gyroPaused ? "gyroscope" : "gyroscope", on: !gyroPaused, label: gyroPaused ? "Turn the gyro on" : "Turn the gyro off") {
                                gyroPaused.toggle()
                                pad.composer.setPaused(gyroPaused)
                                pad.haptics.play(.toggle)
                            }
                        }
                        round("slider.horizontal.3", on: false, label: "Controller options") { options = true }
                    }
                }
            }
        }

        private func status(_ trouble: String?) -> some View {
            VStack(spacing: 2) {
                if let trouble { Text(trouble).foregroundStyle(.orange) }
                else if let slot = link.health.slot {
                    Text("Controller \(slot + 1)").foregroundStyle(.white.opacity(0.75))
                    if !link.health.inGame { Text("Start a game on the Mac") }
                    else if let ms = link.health.roundTripMs { Text("\(ms, specifier: "%.0f") ms round trip").monospacedDigit() }
                } else { Text("All four controllers are taken").foregroundStyle(.orange) }
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(.white.opacity(0.45))
            .multilineTextAlignment(.center)
            .frame(width: 130)
            .allowsHitTesting(false)
        }

        private func round(_ symbol: String, on: Bool, label: String, _ action: @escaping () -> Void) -> some View {
            Button(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(on ? Xbox.brightGreen : .white.opacity(0.6))
                    .frame(width: 44, height: 44)
                    .background(.white.opacity(0.08), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
        }

        // MARK: Finding a Mac
        private var finder: some View {
            VStack(spacing: 18) {
                switch link.state {
                case .connecting(let mac):
                    ProgressView()
                    Text("Connecting to \(mac)…").font(.headline)
                    XboxButton(id: "pad-cancel", title: "Cancel", prominent: false) { link.disconnect() }
                case .asking(let mac, let code):
                    Text("Allow this phone on \(mac)").font(.title3.bold())
                    Text(code).font(.system(size: 54, weight: .bold, design: .monospaced)).foregroundStyle(Xbox.brightGreen)
                    Text("Check that the Mac shows the same number, then click Allow there.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    XboxButton(id: "pad-cancel", title: "Cancel", prominent: false) { link.disconnect() }
                case .refused(let mac):
                    Text("\(mac) didn’t let this phone in").font(.title3.bold())
                    Text("You can ask again in half a minute.").foregroundStyle(.secondary)
                    XboxButton(id: "pad-back", title: "Back", prominent: false) { link.disconnect() }
                default: list
                }
            }
            .frame(maxWidth: 440)
            .padding()
        }

        @ViewBuilder private var list: some View {
            Text("Use as a controller").font(.title2.bold())
            if link.blocked {
                Text("iGreenLight needs the local network to find your Mac. Allow it in Settings → Privacy & Security → Local Network.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                XboxButton(id: "pad-settings", title: "Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            } else if link.macs.isEmpty {
                ProgressView()
                Text("Looking for a Mac with iGreenLight open, on the same Wi-Fi as this phone.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
            } else {
                ForEach(link.macs) { mac in
                    XboxButton(id: "pad-mac-\(mac.id)", title: mac.id, systemImage: "laptopcomputer") { link.connect(mac) }
                }
            }
            XboxButton(id: "pad-close", title: "Close", prominent: false) { dismiss() }
        }
    }

    private struct Surface: UIViewRepresentable {
        let view: PhonePadSurface
        func makeUIView(context: Context) -> PhonePadSurface { view }
        func updateUIView(_ view: PhonePadSurface, context: Context) {}
    }
}

/// The options over the controller.
private struct PhonePadOptions: View {
    let pad: PhonePad
    let mac: String?
    let onLeave: () -> Void
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Play as", selection: $settings.padFirst) {
                        Text("Controller 1").tag(true); Text("Another player").tag(false)
                    }
                    .onChange(of: settings.padFirst) { _, first in pad.link.setFirst(first) }
                } footer: {
                    Text("Games for one player, like GTA Online, only listen to controller 1. For local co-op, play as another player and give this phone its own Xbox profile: press the Xbox button here, then Profile & system → Add or switch. With one profile for both, the phone moves player one.")
                }
                Section("Gyro") {
                    Picker("Turning the phone", selection: $settings.padGyro) {
                        ForEach(PadGyroMode.allCases) { Text($0.label).tag($0) }
                    }
                    if settings.padGyro != .off {
                        Stepper("Sensitivity: \(settings.padGyroSensitivity)", value: $settings.padGyroSensitivity, in: 1...10)
                        if settings.padGyro != .steering { Toggle("Invert up and down", isOn: $settings.padGyroInvert) }
                    }
                }
                Section {
                    Stepper("Dead zone compensation: \(settings.padDeadZone)%", value: $settings.padDeadZone, in: 0...30, step: 2)
                    Toggle("Double-tap a stick to click it (L3, R3)", isOn: $settings.padDoubleTapClick)
                    Toggle("Slide down on LT and RT for a partial pull", isOn: $settings.padAnalogTriggers)
                } header: { Text("Sticks and triggers") } footer: {
                    Text("Games ignore the first part of a stick's travel. Raise the compensation if small movements do nothing; lower it if the camera jumps.")
                }
                Section("Haptics") {
                    Toggle("Click on every button", isOn: $settings.padClicks)
                    Picker("Stick feel", selection: $settings.padStickFeel) {
                        Text("Off").tag(0); Text("Light").tag(60); Text("Full").tag(100); Text("Strong").tag(140)
                    }
                    Picker("Game rumble", selection: $settings.padRumble) {
                        ForEach([0, 50, 75, 100, 150], id: \.self) { Text($0 == 0 ? "Off" : "\($0)%").tag($0) }
                    }
                    Button("Try the rumble") { pad.haptics.play(PadRumble(heavy: 0.8, light: 0.4, durationMs: 500)) }
                }
                if let mac {
                    Section { Button("Disconnect from \(mac)", role: .destructive, action: onLeave) }
                }
            }
            .navigationTitle("Controller")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
        .onDisappear { pad.composer.configure() }
    }
}

/// The way in, on the console page and the sign-in page: a controller needs no Xbox account.
struct PhonePadEntry: View {
    @State private var open = PhonePadScreen.requested
    var body: some View {
        XboxButton(id: "phone-pad", title: "Use as a controller for a Mac", systemImage: "iphone.gen3.radiowaves.left.and.right", prominent: false) { open = true }
            .fullScreenCover(isPresented: $open) { PhonePadScreen() }
    }
}
#endif
