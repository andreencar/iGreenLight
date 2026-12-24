#if os(macOS)
import SwiftUI

/// On the Mac, over the main window and over a stream: a phone asks to be a controller, or has just become one.
/// It takes a click. A controller can't answer it, or a button mashed in a game would let a stranger's phone in.
struct PhonePadCard: View {
    @ObservedObject private var host = PadHost.shared
    @State private var news: String?

    var body: some View {
        VStack {
            if let r = host.request {
                VStack(spacing: 12) {
                    Label("“\(r.name)” wants to be a controller", systemImage: "iphone.gen3").font(.headline)
                    Text(r.code).font(.system(size: 34, weight: .bold, design: .monospaced)).foregroundStyle(Xbox.brightGreen)
                    Text("Allow it if the phone shows the same number.").font(.callout).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button("Don’t Allow") { host.answer(r, allow: false) }
                        Button("Allow") { host.answer(r, allow: true) }.buttonStyle(.borderedProminent)
                    }
                    .controlSize(.large)
                }
                .padding(20)
                .glassPanel(radius: 22)
            } else if let news {
                Label(news, systemImage: "iphone.gen3")
                    .font(.headline)
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .glassPanel(radius: 22)
                    .allowsHitTesting(false)
            }
            Spacer()
        }
        .padding(.top, 44)
        .animation(.default, value: host.request)
        .animation(.default, value: news)
        .onChange(of: host.phones) { old, new in
            if let joined = new.first(where: { p in !old.contains { $0.id == p.id && $0.slot == p.slot } }) {
                news = joined.slot.map { "\(joined.name) is controller \($0 + 1)" } ?? "\(joined.name): all four controllers are taken"
            } else if let left = old.first(where: { p in !new.contains { $0.id == p.id } }) { news = "\(left.name) disconnected" }
        }
        .task(id: news) {
            guard news != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { news = nil }
        }
    }
}

/// Settings → Input.
struct PhonePadSettings: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var host = PadHost.shared

    var body: some View {
        XboxToggleRow(id: "set-phonepads", title: "Let iPhones be controllers",
                      detail: "Open iGreenLight on an iPhone on the same Wi-Fi and choose “Use as a controller for a Mac”. It joins as the second controller, with gyro aiming and vibration. You are asked before a new phone gets in.",
                      isOn: $settings.phonePads)
            .onChange(of: settings.phonePads) { _, on in host.setEnabled(on) }
        ForEach(host.known, id: \.key) { phone in
            XboxRow(id: "set-phonepad-\(phone.key.base64EncodedString())", title: phone.name,
                    detail: host.phones.first { $0.id == phone.key }?.slot.map { "Connected as controller \($0 + 1)" } ?? "Allowed to connect",
                    action: { host.forget(phone) }) { Text("Forget").foregroundStyle(Xbox.secondaryText) }
        }
    }
}
#endif
