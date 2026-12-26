import Testing
import Foundation
@testable import Ghostty

@Suite
struct TabWarmTests {
    @Test func acceptsAnExistingAbsoluteFolder() {
        #expect(TabWarm.isPlainFolder("/tmp"))
        #expect(TabWarm.isPlainFolder(NSHomeDirectory()))
    }

    @Test func rejectsQuoteFollowedByCombiningMark() {
        // `'` + U+0301 is one Character, so a Character-based check misses the quote.
        #expect(!TabWarm.isPlainFolder("/tmp/a'\u{0301}b"))
    }

    @Test func rejectsQuoteFollowedByZeroWidthJoiner() {
        #expect(!TabWarm.isPlainFolder("/tmp/a'\u{200D}b"))
    }

    @Test func rejectsControlCharacters() {
        #expect(!TabWarm.isPlainFolder("/tmp/a\nb"))
        #expect(!TabWarm.isPlainFolder("/tmp/a\rb"))
        #expect(!TabWarm.isPlainFolder("/tmp/a\u{1B}b"))
        #expect(!TabWarm.isPlainFolder("/tmp/a\u{7F}b"))
    }

    @Test func rejectsBackslashRelativeAndMissingPaths() {
        #expect(!TabWarm.isPlainFolder("/tmp/a\\b"))
        #expect(!TabWarm.isPlainFolder("tmp"))
        #expect(!TabWarm.isPlainFolder("/definitely/not/here/\(UUID().uuidString)"))
        #expect(!TabWarm.isPlainFolder(""))
    }
}
