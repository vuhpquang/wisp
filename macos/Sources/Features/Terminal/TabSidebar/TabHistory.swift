import AppKit
import SwiftUI
import Combine

/// A tab that was closed, kept so it can be opened again: its splits, folders, title, color, workspace
/// and group, and for every pane running Claude Code the command that resumes that session.
/// Scrollback is not kept.
struct ClosedTab: Codable, Identifiable, Equatable {
    enum Reason: String, Codable {
        /// Closed by the user (⌘W, the close button, Close Group, …).
        case closed
        /// Its programs exited (or were killed) and the tab closed by itself.
        case programExited
        /// It was open when Wisp crashed or was killed.
        case wispQuitUnexpectedly
    }

    var id = UUID()
    var title: String
    var directory: String?
    var workspaceID: UUID?
    var groupID: UUID?
    var tab: TabLayout.Tab
    var closedAt: Date
    var reason: Reason
    /// Panes that reopen a Claude Code session with `claude --resume`.
    var agentSessions: Int = 0
    /// When a Claude Code session was last seen running in the tab.
    var agentSeenAt: Date?
    /// A pinned tab (a tile shared by every workspace) is pinned again when reopened.
    var isPinned: Bool?
}

/// Recently closed tabs, kept across restarts (owner, 2026-12-21: tabs lost when every program in Wisp
/// was killed at once could not be brought back).
///
/// - Every open tab is described every few seconds (`refresh`), including the Claude Code session each
///   pane runs, so a tab whose programs were just killed can still be reopened with them.
/// - That description is also saved, so the tabs open when Wisp crashes or is killed are offered after
///   the next launch.
/// - The sidebar's workspace menu lists them under Recently Closed; tabs closed together (within a few
///   seconds) reopen together.
final class TabHistoryStore: ObservableObject {
    static let shared = TabHistoryStore(defaults: .ghostty)

    static let closedKey = "TabRecentlyClosed"
    static let snapshotKey = "TabOpenSnapshot"
    static let maxClosed = 40
    static let maxAge: TimeInterval = 14 * 24 * 3600
    /// Tabs closed this close together belong to one batch.
    static let batchGap: TimeInterval = 5
    /// A program exit this recent explains a tab closing by itself.
    static let exitWindow: TimeInterval = 3
    /// A Claude Code session seen this recently is kept with a tab whose program just exited. Longer
    /// ago, the user ended it and kept using the shell, so it isn't resumed.
    static let agentGrace: TimeInterval = 10
    /// This many tabs closing by themselves at once is reported (`tabs_closed_by_exit`).
    static let massCloseCount = 3

    @Published private(set) var tabs: [ClosedTab] {
        didSet { save() }
    }

    private let defaults: UserDefaults
    private var open: [ObjectIdentifier: ClosedTab] = [:]
    private var exited: [ObjectIdentifier: Date] = [:]
    private var suppressed: Set<ObjectIdentifier> = []
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var lastSavedSnapshot: Data?
    private var lastSnapshotWrite = Date.distantPast
    private static let snapshotInterval: TimeInterval = 15
    private var massCloseWork: DispatchWorkItem?
    private var started = false
    /// Wisp is quitting: windows that close now aren't closed tabs.
    var isTerminating = false

    init(defaults: UserDefaults) {
        self.defaults = defaults
        tabs = defaults.data(forKey: Self.closedKey)
            .flatMap { try? JSONDecoder().decode([ClosedTab].self, from: $0) } ?? []
    }

    // MARK: Lifecycle

    /// Start describing open tabs. After a crash or kill, the tabs that were open then are added to
    /// Recently Closed.
    func start(previousRunEnded ending: WispRunState.Ending?) {
        guard !started else { return }
        started = true

        if ending != nil, let snapshot = loadSnapshot(), !snapshot.isEmpty {
            let restoredAt = defaults.object(forKey: Self.snapshotKey + "At") as? Date ?? Date()
            add(snapshot.map {
                var tab = $0
                tab.id = UUID()
                tab.closedAt = restoredAt
                tab.reason = .wispQuitUnexpectedly
                return tab
            })
        }
        prune()

        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.refresh() }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: TabSidebarState.tabsDidChange, object: nil, queue: .main) {
            [weak self] _ in self?.refreshSoon()
        })
        observers.append(center.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.applicationWillTerminate()
        })
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }

    /// A clean quit: macOS restores the open tabs, so the saved description isn't needed.
    private func applicationWillTerminate() {
        timer?.invalidate()
        timer = nil
        defaults.removeObject(forKey: Self.snapshotKey)
        defaults.removeObject(forKey: Self.snapshotKey + "At")
    }

    // MARK: Watching tabs

    private var refreshPending = false

    /// Refresh at most once a second when tabs change often (titles of busy programs).
    private func refreshSoon() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.refreshPending = false
            self?.refresh()
        }
    }

    /// Describe every open tab again.
    func refresh() {
        var next: [ObjectIdentifier: ClosedTab] = [:]
        for controller in TerminalController.all {
            guard let window = controller.window,
                  let described = describe(window, previous: open[ObjectIdentifier(window)]) else { continue }
            next[ObjectIdentifier(window)] = described
        }
        open = next
        saveSnapshot()
    }

    /// The child process of a terminal exited. Called by `Ghostty.App` before the terminal closes.
    func childExited(_ surface: Ghostty.SurfaceView) {
        guard let window = surface.window else { return }
        exited[ObjectIdentifier(window)] = Date()
    }

    /// The next close of `window` isn't a close (e.g. the tab was unloaded).
    func suppressNextClose(_ window: NSWindow) {
        suppressed.insert(ObjectIdentifier(window))
    }

    /// Called right before a terminal tab or window closes.
    func windowWillClose(_ window: NSWindow) {
        guard !isTerminating else { return }
        let key = ObjectIdentifier(window)
        defer {
            open[key] = nil
            exited[key] = nil
        }
        guard suppressed.remove(key) == nil else { return }

        let now = Date()
        let programExited = exited[key].map { now.timeIntervalSince($0) <= Self.exitWindow } ?? false

        // A placeholder or empty tab closed by the user isn't worth keeping.
        let fresh = describe(window, previous: open[key])
        guard var closed = fresh ?? open[key] else { return }
        if !programExited, (window.windowController as? TerminalController)?.surfaceTree.isEmpty ?? true { return }

        closed.closedAt = now
        closed.reason = programExited ? .programExited : .closed
        add([closed])
        if programExited { scheduleMassCloseReport() }
    }

    /// Describe a tab. Panes whose Claude Code session can't be read now (the program just exited)
    /// keep the session from `previous`.
    private func describe(_ window: NSWindow, previous: ClosedTab?) -> ClosedTab? {
        guard let controller = window.windowController as? TerminalController,
              !controller.surfaceTree.isEmpty,
              var tab = TabSidebarModel.layoutTab(of: window, run: { ClaudeSession.resumeCommand(for: $0) })
        else { return nil }

        let now = Date()
        var agents = tab.rootPane.agentCount
        var agentSeenAt: Date? = agents > 0 ? now : nil
        if let previous, previous.agentSessions > agents, let seen = previous.agentSeenAt,
           now.timeIntervalSince(seen) <= Self.agentGrace {
            tab = previous.tab.merging(cwdFrom: tab)
            agents = previous.agentSessions
            agentSeenAt = seen
        }

        let terminal = window as? TerminalWindow
        let directory = controller.focusedSurface?.pwd.map { ($0 as NSString).abbreviatingWithTildeInPath }
        return ClosedTab(
            id: previous?.id ?? UUID(),
            title: window.title.isEmpty ? (directory ?? "Terminal") : window.title,
            directory: directory ?? tab.cwd,
            workspaceID: terminal.map { TabWorkspaceStore.shared.workspaceID(of: $0) },
            groupID: terminal?.tabGroupID,
            tab: tab,
            closedAt: now,
            reason: .closed,
            agentSessions: agents,
            agentSeenAt: agentSeenAt,
            isPinned: terminal?.isTabPinned == true ? true : nil)
    }

    // MARK: Telemetry

    /// Report once when several tabs close by themselves at once (their programs were killed).
    private func scheduleMassCloseReport() {
        massCloseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let batch = self.batches.first,
                  batch.allSatisfy({ $0.reason == .programExited }),
                  batch.count >= Self.massCloseCount else { return }
            WispTelemetry.track("tabs_closed_by_exit", [
                "count": .int(batch.count),
                "agents": .int(batch.reduce(0) { $0 + $1.agentSessions }),
            ])
        }
        massCloseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.exitWindow, execute: work)
    }

    // MARK: Reading

    /// Recently closed tabs, newest first, in batches of tabs closed together.
    var batches: [[ClosedTab]] {
        Self.batches(of: tabs, gap: Self.batchGap)
    }

    static func batches(of tabs: [ClosedTab], gap: TimeInterval) -> [[ClosedTab]] {
        var result: [[ClosedTab]] = []
        for tab in tabs.sorted(by: { $0.closedAt > $1.closedAt }) {
            if let last = result.last?.last, last.closedAt.timeIntervalSince(tab.closedAt) <= gap,
               last.reason == tab.reason {
                result[result.count - 1].append(tab)
            } else {
                result.append([tab])
            }
        }
        return result
    }

    // MARK: Reopening

    /// Open closed tabs again next to `parent`, each in its own workspace and group, and select the
    /// first. Returns how many opened.
    @discardableResult
    func reopen(_ ids: [ClosedTab.ID], from parent: NSWindow) -> Int {
        guard let ghostty = (parent.windowController as? BaseTerminalController)?.ghostty else { return 0 }
        let wanted = ids.compactMap { id in tabs.first { $0.id == id } }
        guard !wanted.isEmpty else { return 0 }
        tabs.removeAll { tab in wanted.contains { $0.id == tab.id } }

        let workspaces = TabWorkspaceStore.shared
        var first: NSWindow?
        var anchor = parent
        // Oldest first, so they line up in the order they were open.
        for closed in wanted.sorted(by: { $0.closedAt < $1.closedAt }) {
            if let id = closed.workspaceID { workspaces.activate(id) }
            guard let window = TabSidebarModel.openTab(closed.tab, from: anchor, ghostty: ghostty)?.window else {
                continue
            }
            if let terminal = window as? TerminalWindow {
                if let id = closed.workspaceID { terminal.workspaceID = id }
                if let group = TabGroupStore.shared.group(closed.groupID) { terminal.tabGroupID = group.id }
                if closed.isPinned == true { terminal.isTabPinned = true }
            }
            first = first ?? window
            anchor = window
        }

        if let first {
            if let id = (first as? TerminalWindow)?.workspaceID { workspaces.activate(id) }
            first.tabGroup?.selectedWindow = first
            first.makeKeyAndOrderFront(nil)
        }
        let opened = wanted.count
        WispTelemetry.track("tabs_reopened", ["count": .int(opened)])
        NotificationCenter.default.post(name: TabSidebarState.tabsDidChange, object: nil)
        return opened
    }

    func remove(_ id: ClosedTab.ID) {
        tabs.removeAll { $0.id == id }
    }

    func clear() {
        tabs.removeAll()
    }

    // MARK: Storage

    private func add(_ closed: [ClosedTab]) {
        var next = closed + tabs
        next.sort { $0.closedAt > $1.closedAt }
        tabs = Array(next.prefix(Self.maxClosed))
    }

    private func prune(now: Date = Date()) {
        let kept = tabs.filter { now.timeIntervalSince($0.closedAt) < Self.maxAge }
        if kept.count != tabs.count { tabs = kept }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(tabs) else { return }
        defaults.set(data, forKey: Self.closedKey)
    }

    private func saveSnapshot() {
        let tabs = open.values.sorted { $0.title < $1.title }.map { tab -> ClosedTab in
            var tab = tab
            tab.closedAt = .distantPast
            return tab
        }
        guard let data = try? JSONEncoder().encode(tabs), data != lastSavedSnapshot else { return }
        // Titles change several times a second (agent spinners). Write at most every 15 s; a change
        // is picked up by the next refresh once the interval has passed.
        let now = Date()
        guard now.timeIntervalSince(lastSnapshotWrite) >= Self.snapshotInterval else { return }
        lastSavedSnapshot = data
        lastSnapshotWrite = now
        defaults.set(data, forKey: Self.snapshotKey)
        defaults.set(now, forKey: Self.snapshotKey + "At")
    }

    private func loadSnapshot() -> [ClosedTab]? {
        defaults.data(forKey: Self.snapshotKey).flatMap { try? JSONDecoder().decode([ClosedTab].self, from: $0) }
    }
}

// MARK: - Layout helpers

extension TabLayout.Pane {
    /// Panes that run a command when reopened (Claude Code sessions).
    var agentCount: Int {
        if let split { return split.panes.reduce(0) { $0 + $1.agentCount } }
        return run == nil ? 0 : 1
    }
}

extension TabLayout.Tab {
    /// This tab with the folders of `other` where `other` knows one and the shape is the same.
    func merging(cwdFrom other: TabLayout.Tab) -> TabLayout.Tab {
        var result = self
        if split == nil, other.split == nil { result.cwd = other.cwd ?? cwd }
        return result
    }
}

// MARK: - Claude Code sessions

/// Finds the Claude Code session a terminal runs, to reopen it with `claude --resume`. Claude Code
/// writes `<config dir>/sessions/<pid>.json` (`sessionId`, `cwd`) for every running session.
enum ClaudeSession {
    struct Info: Equatable {
        var sessionId: String
        var configDir: String?
        var arguments: [String]
    }

    /// The command that resumes the Claude Code session in the terminal's foreground, if it runs one.
    static func resumeCommand(for surface: Ghostty.SurfaceView) -> String? {
        // Only ever called on the main thread (sidebar refresh and tab closing).
        let foreground = MainActor.assumeIsolated { surface.surfaceModel?.foregroundPID }
        guard let pid = foreground, pid > 0 else { return nil }
        let key = pid_t(pid)

        // Reading a process's arguments and environment costs a sysctl per call; the history
        // asks for every tab every few seconds. A process's session doesn't change, so the answer
        // is kept for a while per pid.
        if let cached = commandCache[key], Date().timeIntervalSince(cached.at) < commandCacheTTL {
            return cached.command
        }
        let command = info(pid: key).map(command(for:))
        if commandCache.count > 256 { commandCache.removeAll() }
        commandCache[key] = (Date(), command)
        return command
    }

    /// The Claude Code session in the terminal's foreground, for the usage meter. Kept for a while
    /// per process, like `resumeCommand`.
    static func sessionID(for surface: Ghostty.SurfaceView) -> String? {
        let foreground = MainActor.assumeIsolated { surface.surfaceModel?.foregroundPID }
        guard let pid = foreground, pid > 0 else { return nil }
        let key = pid_t(pid)
        if let cached = sessionCache[key], Date().timeIntervalSince(cached.at) < commandCacheTTL { return cached.id }
        let id = info(pid: key)?.sessionId
        if sessionCache.count > 256 { sessionCache.removeAll() }
        sessionCache[key] = (Date(), id)
        return id
    }

    private static var sessionCache: [pid_t: (at: Date, id: String?)] = [:]

    private static var commandCache: [pid_t: (at: Date, command: String?)] = [:]
    private static let commandCacheTTL: TimeInterval = 10

    static func info(pid: pid_t) -> Info? {
        guard let process = ProcArgs.read(pid), isClaude(process.arguments) else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let configDir = process.environment["CLAUDE_CONFIG_DIR"].map { ($0 as NSString).expandingTildeInPath }
        let dir = configDir ?? home + "/.claude"
        let url = URL(fileURLWithPath: dir).appendingPathComponent("sessions/\(pid).json")
        guard let data = try? Data(contentsOf: url),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sessionId = json["sessionId"] as? String, isSafeToken(sessionId) else { return nil }
        return Info(sessionId: sessionId, configDir: configDir, arguments: process.arguments)
    }

    /// `claude`, or a node running Claude Code's CLI script.
    static func isClaude(_ arguments: [String]) -> Bool {
        guard let first = arguments.first else { return false }
        if (first as NSString).lastPathComponent == "claude" { return true }
        return arguments.dropFirst().first.map { $0.contains("claude-code") && $0.hasSuffix("cli.js") } ?? false
    }

    /// Flags worth keeping when resuming. Prompts and other arguments are dropped so nothing runs twice.
    private static let keptFlags: Set<String> = ["--dangerously-skip-permissions", "--verbose", "--ide"]
    private static let keptOptions: Set<String> = ["--permission-mode", "--model", "--add-dir", "--settings",
                                                   "--mcp-config", "--agent", "--effort"]

    /// `[CLAUDE_CONFIG_DIR=…] claude [kept flags] --resume <id>`.
    static func command(for info: Info) -> String {
        var parts: [String] = []
        if let dir = info.configDir { parts.append("CLAUDE_CONFIG_DIR=" + shellQuoted(abbreviated(dir))) }
        parts.append("claude")

        var index = 1
        let args = info.arguments
        while index < args.count {
            let arg = args[index]
            let (flag, inlineValue) = splitOption(arg)
            if keptFlags.contains(flag) {
                parts.append(flag)
            } else if keptOptions.contains(flag) {
                if let inlineValue {
                    parts.append(flag + "=" + shellQuoted(inlineValue))
                } else if index + 1 < args.count {
                    parts.append(flag)
                    parts.append(shellQuoted(args[index + 1]))
                    index += 1
                }
            }
            index += 1
        }
        parts.append("--resume")
        parts.append(info.sessionId)
        return parts.joined(separator: " ")
    }

    private static func splitOption(_ arg: String) -> (String, String?) {
        guard arg.hasPrefix("--"), let eq = arg.firstIndex(of: "=") else { return (arg, nil) }
        return (String(arg[..<eq]), String(arg[arg.index(after: eq)...]))
    }

    /// `~/…` stays unquoted so the shell expands it.
    private static func abbreviated(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    static func shellQuoted(_ value: String) -> String {
        if value.range(of: "^[A-Za-z0-9_./~:=@%+-]+$", options: .regularExpression) != nil,
           !value.hasPrefix("~") || value.range(of: "^~(/[A-Za-z0-9_./:=@%+-]*)?$", options: .regularExpression) != nil {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Session ids are UUIDs; anything else is not typed into a shell.
    static func isSafeToken(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z0-9-]{1,64}$", options: .regularExpression) != nil
    }
}

/// The arguments and environment of a process of this user, from `KERN_PROCARGS2`.
enum ProcArgs {
    struct Process: Equatable {
        var arguments: [String]
        var environment: [String: String]
    }

    static func read(_ pid: pid_t) -> Process? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return parse(Array(buffer.prefix(size)))
    }

    /// argc (Int32), the executable path, NUL padding, argv, then the environment, each ending in NUL.
    static func parse(_ buffer: [UInt8]) -> Process? {
        guard buffer.count > MemoryLayout<Int32>.size else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        while index < buffer.count, buffer[index] != 0 { index += 1 }
        while index < buffer.count, buffer[index] == 0 { index += 1 }

        func next() -> String? {
            guard index < buffer.count else { return nil }
            let start = index
            while index < buffer.count, buffer[index] != 0 { index += 1 }
            defer { index += 1 }
            return String(decoding: buffer[start..<index], as: UTF8.self)
        }

        var arguments: [String] = []
        while arguments.count < argc, let arg = next() { arguments.append(arg) }
        var environment: [String: String] = [:]
        while let entry = next(), !entry.isEmpty {
            guard let eq = entry.firstIndex(of: "=") else { continue }
            environment[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
        }
        return Process(arguments: arguments, environment: environment)
    }
}

// MARK: - Menu

/// "Recently Closed" in the sidebar's workspace menu: the last batch of tabs closed together first,
/// then single tabs, newest first.
struct TabRecentlyClosedMenu: View {
    @ObservedObject private var store = TabHistoryStore.shared
    let model: TabSidebarModel

    private static let shown = 15

    var body: some View {
        Menu("Recently Closed") {
            let batches = store.batches
            if batches.isEmpty {
                Text("No Recently Closed Tabs")
            } else {
                if let batch = batches.first, batch.count > 1 {
                    Button(Self.batchTitle(batch)) {
                        WispTelemetry.featureOpened("recently_closed")
                        model.reopenClosed(batch.map(\.id))
                    }
                    Divider()
                }
                ForEach(store.tabs.prefix(Self.shown)) { tab in
                    Button {
                        WispTelemetry.featureOpened("recently_closed")
                        model.reopenClosed([tab.id])
                    } label: {
                        Text(Self.title(tab))
                    }
                }
                Divider()
                Button("Clear Recently Closed") { store.clear() }
            }
        }
    }

    static func batchTitle(_ batch: [ClosedTab]) -> String {
        let time = (batch.first?.closedAt ?? Date()).formatted(date: .omitted, time: .shortened)
        switch batch.first?.reason {
        case .wispQuitUnexpectedly: return "Reopen \(batch.count) Tabs Open When Wisp Quit Unexpectedly"
        case .programExited: return "Reopen \(batch.count) Tabs Whose Programs Exited at \(time)"
        default: return "Reopen \(batch.count) Tabs Closed at \(time)"
        }
    }

    /// "Title — ~/folder · Claude Code", shortened.
    static func title(_ tab: ClosedTab) -> String {
        var parts = [String(tab.title.prefix(40))]
        if let directory = tab.directory, directory != tab.title { parts.append(String(directory.suffix(40))) }
        var text = parts.joined(separator: " — ")
        if tab.isPinned == true { text += " · Pinned" }
        if tab.agentSessions > 0 { text += tab.agentSessions == 1 ? " · Claude Code" : " · \(tab.agentSessions) Claude Code" }
        return text
    }
}
