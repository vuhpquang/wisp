import AppKit
import SwiftUI

/// The one switch for the animations of Wisp's own surfaces: while Reduce Motion is on
/// (System Settings > Accessibility > Display), a change shows at once. Use `withWispAnimation`
/// instead of `withAnimation` in Wisp's folders.
enum WispMotion {
    static var isReduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// The animation to use, or nil for none.
    static func animation(_ animation: Animation?, reduced: Bool = isReduced) -> Animation? {
        reduced ? nil : animation
    }
}

/// `withAnimation` for Wisp's own surfaces: without movement while Reduce Motion is on.
func withWispAnimation<Result>(
    _ animation: Animation? = .default, _ body: () throws -> Result
) rethrows -> Result {
    try withAnimation(WispMotion.animation(animation), body)
}
