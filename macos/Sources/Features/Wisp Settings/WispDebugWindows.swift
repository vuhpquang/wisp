#if DEBUG
import AppKit
import SwiftUI

/// Opens Wisp's own windows at launch, so a debug build can be looked at
/// without a mouse (clicks sent by a script don't reach a background app).
///
/// `WISP_OPEN=about,changelog,agents,schedules,editor,awake,settings,commit,secrets` lists the
/// windows and `WISP_DIFF_FOLDER` is the repository of the commit and changelog windows. The
/// appearance follows the terminal theme, so for light and dark start it with
/// a `GHOSTTY_CONFIG_PATH` whose background is light or dark. Take pictures with
/// `screencapture -l <window number>`.
enum WispDebugWindows {
    private static var kept: [Any] = []

    static func openFromEnvironment() {
        let environment = ProcessInfo.processInfo.environment
        guard let names = environment["WISP_OPEN"] else { return }
        // Once the config has set the appearance.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            for name in names.split(separator: ",") { open(String(name), folder: environment["WISP_DIFF_FOLDER"]) }
        }
    }

    private static func open(_ name: String, folder: String?) {
        switch name {
        case "about":
            AboutController.shared.show()
        case "changelog":
            // A debug build has no CHANGELOG.md of its own: take the one in WISP_DIFF_FOLDER.
            let file = URL(fileURLWithPath: folder ?? "").appendingPathComponent("CHANGELOG.md")
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            WispChangelogWindowController.shared.show(Array(WispChangelog.parse(text).prefix(2)))
        case "agents":
            AgentMonitorWindowController.shared.toggle()
        case "schedules":
            ScheduledRunsWindowController.shared.show()
        case "editor":
            var schedule = WispSchedule(name: "Morning review", kind: .prompt)
            schedule.text = "List what changed in this repository since yesterday, and anything that looks unfinished."
            show(ScheduleEditor(schedule: schedule, isNew: true, onSave: { _ in }), title: "Editor")
        case "awake":
            show(KeepAwakePopover(), title: "Keep Awake")
        case "settings":
            WispSettingsWindowController.shared.show()
            show(WispAgentSettings().frame(width: 740, height: 200), title: "Agent Settings")
        case "commit":
            var item = SuperNodeItem(kind: .diff, frame: CGRect(origin: .zero, size: SuperNodeItem.Kind.diff.defaultSize))
            item.directory = folder
            let node = SuperNodeDiffView(item: item)
            let window = window(title: "Commit")
            window.setContentSize(item.kind.defaultSize)
            node.frame = window.contentLayoutRect
            node.autoresizingMask = [.width, .height]
            window.contentView?.addSubview(node)
            node.reload()
            kept.append(node)
            // Drafts for real, so only when asked for.
            if ProcessInfo.processInfo.environment["WISP_DRAFT"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    node.model.draftMessage { findings, _, answer in
                        Ghostty.logger.info("found \(findings.count) possible secrets")
                        answer(.cancel)
                    }
                }
            }
        case "secrets":
            let alert = SuperNodeDiffView.secretAlert([
                .init(path: "server/.env", kind: ".env file"),
                .init(path: "server/config.ts", kind: "password or key"),
            ], canLeaveOut: true)
            alert.layout()
            alert.window.title = "Secrets"
            alert.window.makeKeyAndOrderFront(nil)
            kept.append(alert)
        default:
            Ghostty.logger.warning("unknown window in WISP_OPEN: \(name, privacy: .public)")
        }
    }

    private static func show(_ view: some View, title: String) {
        let window = window(title: title)
        window.contentView = NSHostingView(rootView: view)
    }

    private static func window(title: String) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 300, height: 200),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.makeKeyAndOrderFront(nil)
        kept.append(window)
        return window
    }
}
#endif
