import AppKit
import Combine

/// Whether ⌘ is held while Wisp is active. Tab rows show their ⌘1–⌘9 number
/// only then, so the sidebar stays quiet the rest of the time.
final class TabCommandKeyMonitor: ObservableObject {
    static let shared = TabCommandKeyMonitor()

    @Published private(set) var isHeld = false

    private init() {
        NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.isHeld = event.modifierFlags.contains(.command)
            return event
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.isHeld = false
        }
    }
}
