import Foundation
import Testing
@testable import iGreenLight

struct MacUpdatesTests {
    @Test func comparesReleaseTagsNumerically() throws {
        let data = Data(#"{"tag_name":"v0.10.0","assets":[{"name":"iGreenLight-0.10.0.dmg"}]}"#.utf8)
        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        #expect(release.hasDiskImage)
        #expect(try release.newerVersion(than: "0.9.9") == "0.10.0")
        #expect(try release.newerVersion(than: "0.10.0") == nil)
        #expect(try release.newerVersion(than: "1.0.0") == nil)
    }

    @Test func ignoresNonMacAssetsAndRejectsFeedTag() {
        let feed = GitHubRelease(tag_name: "mac-updates", assets: [.init(name: "appcast.xml")])
        #expect(!feed.hasDiskImage)
        #expect(throws: URLError.self) { try feed.newerVersion(than: "0.7.0") }
    }

    @MainActor @Test func testHostDoesNotStartSparkle() {
        #expect(!MacUpdates.shared.configured)
        #expect(MacUpdates.shared.responds(to: NSSelectorFromString("updater:mayPerformUpdateCheck:error:")))
        #expect(MacUpdates.shared.responds(to: NSSelectorFromString("updater:shouldProceedWithUpdate:updateCheck:error:")))
    }
}
