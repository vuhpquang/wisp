import AppKit
import Testing
@testable import Ghostty

/// With vertical tabs the native tab bar is hidden, but its tab buttons keep
/// their frames on top of the titlebar. Clicks there belong to the titlebar.
@MainActor
@Suite(.serialized)
struct HiddenTabBarTests {
    @Test func titlebarClicksIgnoreHiddenTabs() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate)
        let first = TerminalController.newWindow(app.ghostty)
        try await Task.sleep(for: .milliseconds(500))
        for _ in 0..<3 {
            _ = TerminalController.newTab(app.ghostty, from: first.window)
            try await Task.sleep(for: .milliseconds(300))
        }
        let group = try #require(first.window?.tabGroup)
        defer {
            for window in group.windows {
                (window.windowController as? TerminalController)?.surfaceTree = .init()
                window.close()
            }
        }

        let window = try #require(group.selectedWindow as? TerminalWindow)
        try #require(window.usesVerticalTabs)
        try #require(group.windows.count == 4)

        for x in [500.0, 200, 350, 620] {
            // Start from a size that zooming always changes.
            window.setFrame(NSRect(x: 200, y: 200, width: 800, height: 500), display: true)
            // AppKit only zooms when the second click follows the first quickly.
            for clickCount in [1, 2] {
                let point = NSPoint(x: x, y: window.frame.height - 14)
                func event(_ type: NSEvent.EventType) throws -> NSEvent {
                    try #require(NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil,
                        eventNumber: 0, clickCount: clickCount, pressure: 1))
                }
                let before = window.frame
                NSApp.postEvent(try event(.leftMouseUp), atStart: false)
                NSApp.sendEvent(try event(.leftMouseDown))
                try await Task.sleep(for: .milliseconds(100))
                // Let the zoom animation finish before the next click.
                if clickCount == 2 { try await Task.sleep(for: .milliseconds(900)) }

                #expect(group.selectedWindow === window)
                let editors = window.tabBarView?.descendants(withClassName: "NSTextField")
                    .filter { ($0 as? NSTextField)?.isEditable == true } ?? []
                #expect(editors.isEmpty, "A hidden tab's title is being edited")
                if clickCount == 2 { #expect(window.frame != before, "Double-click at \(x) should zoom") }
            }
        }

        // Rename falls back to the dialog instead of an invisible text field.
        #expect(!window.beginInlineTabTitleEdit(for: window))
    }
}
