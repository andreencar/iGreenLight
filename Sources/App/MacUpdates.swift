#if os(macOS)
import AppKit
import Combine
import Sparkle

struct GitHubRelease: Decodable {
    struct Asset: Decodable { let name: String }
    let tag_name: String
    let assets: [Asset]

    var hasDiskImage: Bool { assets.contains { $0.name.hasSuffix(".dmg") } }

    func newerVersion(than current: String) throws -> String? {
        let version = tag_name.hasPrefix("v") ? String(tag_name.dropFirst()) : tag_name
        guard version.first?.isNumber == true else { throw URLError(.cannotParseResponse) }
        return SUStandardVersionComparator.default.compareVersion(version, toVersion: current) == .orderedDescending
            ? version : nil
    }
}

@MainActor
final class MacUpdates: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = MacUpdates()
    private var controller: SPUStandardUpdaterController?
    @Published private(set) var canCheck = true
    @Published private(set) var automatic = false
    var configured: Bool { controller != nil }

    private override init() {
        super.init()
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        #if DEBUG
        guard !CommandLine.arguments.contains("--ui-demo"), !SelfTest.requested,
              !Probe.requested, !SmartGlass.requested else { return }
        #endif
        guard let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: key)?.count == 32 else { return }

        let driver = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        controller = driver
        driver.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
        driver.updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automatic)
    }

    func setAutomatic(_ enabled: Bool) {
        controller?.updater.automaticallyChecksForUpdates = enabled
    }

    func check() {
        guard canCheck else { return }
        if StreamSession.hasActive {
            let alert = NSAlert()
            alert.messageText = "End your stream before checking for updates."
            alert.runModal()
        } else if let controller {
            controller.checkForUpdates(nil)
        } else {
            canCheck = false
            Task { await checkGitHubRelease() }
        }
    }

    // Before the publisher supplies a signing key, only link to the official release page.
    private func checkGitHubRelease() async {
        defer { canCheck = true }
        let alert = NSAlert()
        var offerRelease = true
        do {
            let url = URL(string: "https://api.github.com/repos/andreencar/iGreenLight/releases/latest")!
            let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 15))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            guard let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            else { throw URLError(.cannotParseResponse) }
            if let version = try release.newerVersion(than: current) {
                alert.messageText = "iGreenLight \(version) is available"
                let hasDMG = release.hasDiskImage
                alert.informativeText = "You have \(current). " + (hasDMG
                    ? "Download the Mac disk image from GitHub to update manually."
                    : "The Mac disk image hasn't been published yet.")
            } else {
                offerRelease = false
                alert.messageText = "You're up to date"
                alert.informativeText = "Installed version: \(current)"
            }
        } catch {
            alert.messageText = "Couldn't check for updates"
            alert.informativeText = "You can check the latest release on GitHub."
        }
        guard !StreamSession.hasActive else { return }
        if offerRelease { alert.addButton(withTitle: "View on GitHub") }
        alert.addButton(withTitle: offerRelease ? "Cancel" : "OK")
        if alert.runModal() == .alertFirstButtonReturn && offerRelease {
            NSWorkspace.shared.open(URL(string: "https://github.com/andreencar/iGreenLight/releases/latest")!)
        }
    }

    private func requireIdle() throws {
        if StreamSession.hasActive {
            throw NSError(domain: "iGreenLight.Updates", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "A stream is in progress. Try again later."])
        }
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        try requireIdle()
    }

    // A stream may have started while Sparkle fetched the feed.
    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate update: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        try requireIdle()
    }
}
#endif
