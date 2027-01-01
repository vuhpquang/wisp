import Foundation
import SwiftUI
import Testing
@testable import Ghostty

/// What an installed copy makes of a new release, and the Reduce Motion switch.
struct WispReleaseTests {
    @Test(arguments: ["0.1.0", "0.4.3", "0.10.0", "0.99.99"])
    func onePointZeroIsNewerThanEvery0x(old: String) {
        #expect(WispChangelog.compare(old, "1.0.0") == .orderedAscending)
        #expect(WispChangelog.compare("1.0.0", old) == .orderedDescending)
    }

    @Test func comparesNumbersNotText() {
        #expect(WispChangelog.compare("1.0", "1.0.0") == .orderedSame)
        #expect(WispChangelog.compare("1.10.0", "1.9.0") == .orderedDescending)
    }

    /// The changelog of this checkout, as the build scripts and What's New read it.
    @Test func changelogStartsWithItsNewestVersion() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CHANGELOG.md")
        let releases = WispChangelog.parse(try String(contentsOf: url, encoding: .utf8))
        let newest = try #require(releases.first)
        #expect(!newest.lines.isEmpty)
        #expect(newest.date != nil)
        for older in releases.dropFirst() {
            #expect(WispChangelog.compare(older.version, newest.version) == .orderedAscending)
        }
    }

    @Test func reduceMotionDropsTheAnimation() {
        #expect(WispMotion.animation(.easeOut(duration: 0.15), reduced: true) == nil)
        #expect(WispMotion.animation(.easeOut(duration: 0.15), reduced: false) == .easeOut(duration: 0.15))
    }
}
