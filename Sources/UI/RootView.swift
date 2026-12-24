import SwiftUI

enum HomeTab: String, CaseIterable {
    case consoles = "Consoles", cloud = "Cloud Gaming", settings = "Settings"
    var icon: String { switch self { case .consoles: "gamecontroller"; case .cloud: "cloud"; case .settings: "gearshape" } }
}

extension Notification.Name {
    /// Posted by the Mac's Settings… menu item (⌘,).
    static let showSettingsTab = Notification.Name("showSettingsTab")
}

/// One selection shared by native navigation, controller shoulders and the Settings command.
struct RootView: View {
    @EnvironmentObject var auth: AuthManager
    @EnvironmentObject var library: LibraryModel
    @ObservedObject private var nav = PadNavigator.shared
    @State private var tab: HomeTab = .consoles
    /// A phone on its side. The tab already names the page, so the title bar goes; what it held (and the button
    /// hints) moves into the free corners beside the tab bar, and the page gets the height.
    @Environment(\.verticalSizeClass) private var heightClass
    private var short: Bool { heightClass == .compact }
    #if os(iOS)
    @State private var streaming: StreamTarget?
    @State private var touchTest = TouchGamepadTestView.requested
    #else
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        ZStack {
            switch auth.state {
            case .signedIn: home
            default: SignInView()
            }
        }
        #if os(macOS)
        .overlay { PhonePadCard() }
        #endif
        .tint(Xbox.accent)
        .padKeyboard()
        // Signed out (or the sign-in expired): end that account's streams and drop its consoles and games.
        .onChange(of: auth.state) { old, new in
            guard old == .signedIn, new != .signedIn else { return }
            _ = StreamSession.stopAllForTermination(reason: "Signed out.")
            library.clear()
        }
        #if os(iOS)
        .background(GamepadEventsOwner())
        .fullScreenCover(item: $streaming) { target in
            StreamContainer(target: target)
                .environmentObject(auth)
                .environmentObject(AppSettings.shared)
        }
        .fullScreenCover(isPresented: $touchTest) { TouchGamepadTestView() }
        #endif
    }

    private var home: some View {
        navigation
            // Only Settings reads how it was reached; a bumper press that led elsewhere must not be remembered.
            .onChange(of: tab) { if tab != .settings { nav.arrivedBy = 0 }; nav.resetFocus() }
        #if os(iOS)
        .environment(\.startStream, StartStreamAction { streaming = $0 })
        #else
        .environment(\.startStream, StartStreamAction { target in
            // One stream at a time: a second request brings the running one to the front.
            if StreamSession.hasActive, let w = StreamWindow.current { w.makeKeyAndOrderFront(nil) }
            else { openWindow(id: "stream", value: target) }
        })
        #endif
        .onAppear { nav.onTab = { step in select(step) } }
        .onReceive(NotificationCenter.default.publisher(for: .showSettingsTab)) { _ in nav.arrivedBy = 0; tab = .settings; nav.resetFocus() }
    }

    private func select(_ step: Int) {
        let all = HomeTab.allCases
        let i = (all.firstIndex(of: tab)! + step + all.count) % all.count
        tab = all[i]
    }

    @ViewBuilder private var navigation: some View {
        #if os(macOS)
        NavigationSplitView {
            List(selection: $tab) {
                ForEach(HomeTab.allCases, id: \.self) { item in
                    Label(item.rawValue, systemImage: item.icon)
                        .padding(.vertical, 4)
                        .tag(item)
                        .xboxFocus(nav.isFocused("tab-\(item.rawValue)"), scale: 1)
                        .padFocusable("tab-\(item.rawValue)", priority: -1) { tab = item }
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("iGreenLight")
            .navigationSplitViewColumnWidth(min: 168, ideal: 202, max: 260)
            .safeAreaInset(edge: .bottom) {
                Button { tab = .settings } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.largeTitle).symbolRenderingMode(.hierarchical)
                            .foregroundStyle(Xbox.accent)
                        Text(auth.gamertag ?? "Account").font(.headline).lineLimit(1)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(18)
            }
        } detail: {
            page(tab)
                .navigationTitle(tab.rawValue)
        }
        #else
        TabView(selection: $tab) {
            ForEach(HomeTab.allCases, id: \.self) { item in
                NavigationStack {
                    page(item)
                        .navigationTitle(item.rawValue)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar(short ? .hidden : .automatic, for: .navigationBar)
                }
                .tabItem { Label(item.rawValue, systemImage: item.icon) }
                .tag(item)
            }
        }
        .overlay(alignment: .bottom) { if short { corners } }
        #endif
    }

    #if os(iOS)
    /// Refresh on the left of the tab bar, the bumpers on the right.
    private var corners: some View {
        HStack(spacing: 0) {
            Group {
                switch tab {
                case .consoles: refresh(library.loadingConsoles) { await library.loadConsoles(auth) }
                case .cloud: refresh(library.loadingCloud) { await library.loadCloud(auth) }
                case .settings: Color.clear.frame(height: 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(width: 360, height: 1).allowsHitTesting(false)
            Group {
                // Before iOS 26 the tab bar fills the whole width: there is no free corner for the hints.
                if #available(iOS 26, *) {
                    ViewThatFits(in: .horizontal) {
                        PadHints(hints: (tab == .cloud ? [(.x, "Search")] : []) + [(.lb, ""), (.rb, "Switch tab")], below: 0)
                        PadHints(hints: (tab == .cloud ? [(.x, "Search")] : []) + [(.lb, ""), (.rb, "")], below: 0)
                        PadHints(hints: [(.lb, ""), (.rb, "")], below: 0)
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func refresh(_ loading: Bool, _ load: @escaping () async -> Void) -> some View {
        Button { byHand("Refresh") { Task { await load() } } } label: {
            Group {
                if loading { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
            }
            .font(.body.weight(.semibold))
            .frame(width: 44, height: 44).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassPanel(radius: 22)
        .disabled(loading)
        .accessibilityLabel("Refresh")
        .xboxFocus(nav.isFocused("corner-refresh"), corner: 22, scale: 1)
        .padFocusable("corner-refresh", priority: -1) { if !loading { Task { await load() } } }
    }
    #endif

    @ViewBuilder private func page(_ item: HomeTab) -> some View {
        VStack(spacing: 0) {
            switch item {
            case .consoles:
                ConsoleListView()
                #if os(iOS)
                PhonePadEntry().padding(.vertical, 8)
                #endif
            case .cloud: CloudLibraryView()
            case .settings: SettingsView()
            }
            if !short { PadHints(hints: [(.a, "Select")] + (item == .cloud ? [(.x, "Search")] : []) + [(.lb, ""), (.rb, "Switch tab")]) }
        }
    }
}

struct LibraryRefresh: ToolbarContent {
    let id: String
    let loading: Bool
    let action: () -> Void
    @ObservedObject private var nav = PadNavigator.shared

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button { byHand("Refresh", action) } label: {
                if loading { ProgressView().controlSize(.small) }
                else { Label("Refresh", systemImage: "arrow.clockwise") }
            }
            .disabled(loading)
            .accessibilityLabel("Refresh")
            .help("Refresh")
            .xboxFocus(nav.isFocused(id), scale: 1)
            .padFocusable(id) { if !loading { action() } }
        }
    }
}

/// Settings → Show log.
struct LogView: View {
    let onClose: () -> Void
    @State private var lines: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                XboxButton(id: "log-back", title: "Back", systemImage: "chevron.left", prominent: false, action: onClose)
                XboxButton(id: "log-reload", title: "Reload", systemImage: "arrow.clockwise", prominent: false) { lines = Log.shared.snapshot() }
                #if os(iOS)
                ShareLink(item: Log.shared.logFileURL) { Label("Share", systemImage: "square.and.arrow.up") }
                    .padding(.leading, 6)
                #else
                XboxButton(id: "log-reveal", title: "Reveal in Finder", systemImage: "folder", prominent: false) { Platform.reveal(Log.shared.logFileURL) }
                #endif
                Spacer()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
                            Text(l).font(.system(.caption, design: .monospaced)).foregroundStyle(.primary)
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).id(i)
                        }
                    }
                    .padding(10)
                }
                .background(Xbox.surface, in: RoundedRectangle(cornerRadius: Xbox.corner))
                .onAppear {
                    lines = Log.shared.snapshot()
                    DispatchQueue.main.async { proxy.scrollTo(lines.count - 1) }
                }
            }
        }
        .padding(20)
        .padScope("log", onBack: onClose)
    }
}
