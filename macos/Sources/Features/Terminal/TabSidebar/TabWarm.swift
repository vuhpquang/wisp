import AppKit
import GhosttyKit

/// A terminal started in the background, so the next new tab shows its prompt at once.
///
/// Starting a shell takes a while (the user's profile runs in it), and a new tab used to wait for that.
/// Wisp keeps one terminal ready and gives it to the next ⌘T. Until then it belongs to no window, so
/// the window lists, the tab sidebar and window restoration never see it.
enum TabWarm {
    private static var view: Ghostty.SurfaceView?

    /// How long after a handover the next warm terminal starts, so the handover itself isn't slowed.
    private static let nextDelay: TimeInterval = 0.5

    /// Starts the warm terminal, if none is ready. Called at launch and after each handover.
    static func prepare(_ ghostty: Ghostty.App) {
        guard view == nil, let app = ghostty.app else { return }
        view = Ghostty.SurfaceView(app, baseConfig: nil)
    }

    /// The ready terminal for a new tab that inherits `config`, or nil when it can't stand in for it
    /// (the new tab has its own command, input or environment).
    static func take(_ ghostty: Ghostty.App, inheriting config: Ghostty.SurfaceConfiguration?) -> Ghostty.SurfaceView? {
        guard let view else { return nil }
        // The folder is typed into the shell, so only a plain existing folder may be used. Anything
        // else (a path with control characters, quotes or backslashes) gets a normal new terminal.
        let directory = config?.workingDirectory ?? NSHomeDirectory()
        guard isPlainFolder(directory) else { return nil }
        if let config {
            guard (config.command ?? "").isEmpty,
                  config.initialInput == nil,
                  config.environmentVariables.isEmpty else { return nil }
        }
        self.view = nil

        // The new tab starts where the focused terminal is, as a tab inherits it. The warm terminal's
        // own folder isn't predictable, so it always changes to the folder (home when there is none).
        // `text:` sends the keys as typed. A paste would leave the command at the prompt
        // (the shell has bracketed paste on), so the Return is sent with it.
        let command = "cd -- \(quoted(directory)) && clear"
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\")
        _ = MainActor.assumeIsolated { view.surfaceModel?.perform(action: "text:\(escaped)\\r") }
        adjustFontSize(of: view, to: config?.fontSize)

        DispatchQueue.main.asyncAfter(deadline: .now() + nextDelay) { prepare(ghostty) }
        return view
    }

    /// Tabs inherit the font size of the focused terminal (after ⌘+ / ⌘-). The warm terminal has the
    /// default size, so the difference is applied with Ghostty's own font size actions.
    private static func adjustFontSize(of view: Ghostty.SurfaceView, to size: Float32?) {
        guard let size, let surface = view.surface else { return }
        let defaultSize = Ghostty.SurfaceConfiguration(
            from: ghostty_surface_inherited_config(surface, GHOSTTY_SURFACE_CONTEXT_TAB)
        ).fontSize
        guard let defaultSize, defaultSize != size else { return }
        let delta = abs(size - defaultSize)
        let action = size > defaultSize ? "increase_font_size" : "decrease_font_size"
        let command = "\(action):\(String(format: "%g", Double(delta)))"
        _ = ghostty_surface_binding_action(surface, command, UInt(command.utf8.count))
    }

    /// An absolute path to an existing folder with no control characters, quotes or backslashes.
    private static func isPlainFolder(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("'"), !path.contains("\\") else { return false }
        guard !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// A string for the shell, in single quotes.
    private static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
