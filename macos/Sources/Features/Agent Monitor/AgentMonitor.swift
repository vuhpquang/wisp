import AppKit
import Combine
import SwiftUI

/// A terminal running a coding agent such as Claude Code, as shown in the
/// Agent Monitor.
struct AgentSession: Identifiable, Equatable {
    enum Status: Int, Comparable {
        case needsInput, error, working, idle

        static func < (lhs: Status, rhs: Status) -> Bool { lhs.rawValue < rhs.rawValue }

        var label: String {
            switch self {
            case .needsInput: "Needs input"
            case .error: "Error"
            case .working: "Working"
            case .idle: "Idle"
            }
        }

        var color: Color {
            switch self {
            case .needsInput: .orange
            case .error: .red
            case .working: .accentColor
            case .idle: .secondary
            }
        }
    }

    let id: ObjectIdentifier
    let title: String
    let status: Status
    let directory: String?
    let branch: String?
    let workspace: TabWorkspace?
    let runningSince: Date?
    /// The Claude Code session it runs, to find its token use.
    let claudeSessionID: String?
    weak var surface: Ghostty.SurfaceView?
    weak var window: NSWindow?

    static func == (lhs: AgentSession, rhs: AgentSession) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.status == rhs.status
            && lhs.directory == rhs.directory && lhs.branch == rhs.branch
            && lhs.workspace == rhs.workspace && lhs.runningSince == rhs.runningSince
            && lhs.claudeSessionID == rhs.claudeSessionID
    }
}

/// Finds agent sessions in every terminal, refreshing while the monitor is open.
final class AgentMonitorModel: ObservableObject {
    @Published private(set) var sessions: [AgentSession] = []

    private var timer: Timer?

    /// Words in a terminal title that identify a coding agent.
    private static let agentNames = ["claude", "codex", "gemini", "aider", "opencode", "cursor-agent", "amp", "copilot"]

    /// Claude Code puts a spinner or star at the start of its title.
    private static let agentMarkers: Set<Character> = ["✳", "✶", "✻", "✽", "✢", "·", "*"]

    func start() {
        refresh()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func refresh() {
        var found: [AgentSession] = []
        for controller in TerminalController.all {
            guard let window = controller.window else { continue }
            for surface in controller.surfaceTree {
                guard Self.isAgent(surface) else { continue }
                found.append(Self.session(for: surface, in: window, controller: controller))
            }
        }
        found.sort { ($0.status, $0.title) < ($1.status, $1.title) }
        if found != sessions { sessions = found }
    }

    private static func isAgent(_ surface: Ghostty.SurfaceView) -> Bool {
        let title = surface.title.trimmingCharacters(in: .whitespaces)
        if let first = title.first, agentMarkers.contains(first) || isSpinner(first) { return true }
        let lowered = title.lowercased()
        return agentNames.contains { lowered.contains($0) }
    }

    private static func isSpinner(_ char: Character) -> Bool {
        // Braille spinners used by most CLIs: ⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏
        char.unicodeScalars.first.map { (0x2800...0x28FF).contains($0.value) } ?? false
    }

    /// The status of a terminal running a coding agent, or nil if it isn't
    /// running one.
    static func agentStatus(of surface: Ghostty.SurfaceView) -> AgentSession.Status? {
        guard isAgent(surface) else { return nil }
        return status(of: surface, title: surface.title)
    }

    private static func status(of surface: Ghostty.SurfaceView, title: String) -> AgentSession.Status {
        let report = surface.progressReport
        if report?.state == .error { return .error }
        if surface.bell { return .needsInput }
        if let report, report.state != .remove { return .working }
        if let first = title.first, isSpinner(first) { return .working }
        return .idle
    }

    private static func session(
        for surface: Ghostty.SurfaceView,
        in window: NSWindow,
        controller: BaseTerminalController
    ) -> AgentSession {
        let title = surface.title.isEmpty ? window.title : surface.title
        let command = TabCommandTracker.shared.state(of: surface)

        let status = status(of: surface, title: title)
        let pwd = surface.pwd.flatMap { $0.isEmpty ? nil : $0 }
        let store = TabWorkspaceStore.shared
        let workspaceID = store.workspaceID(of: window)
        var runningSince: Date?
        if case .running(let since) = command { runningSince = since }

        return AgentSession(
            id: ObjectIdentifier(surface),
            title: title,
            status: status,
            directory: pwd.map { ($0 as NSString).abbreviatingWithTildeInPath },
            branch: pwd.flatMap(TabGitInfo.branch(at:)),
            workspace: store.workspaces.first { $0.id == workspaceID },
            runningSince: runningSince,
            claudeSessionID: ClaudeSession.sessionID(for: surface),
            surface: surface,
            window: window)
    }

    /// Bring a session's tab and split to the front.
    func focus(_ session: AgentSession) {
        guard let window = session.window else { return }
        if let workspace = session.workspace { TabWorkspaceStore.shared.activate(workspace.id) }
        window.tabGroup?.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
        if let surface = session.surface,
           let controller = window.windowController as? BaseTerminalController {
            controller.focusSurface(surface)
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - Window

final class AgentMonitorWindowController: NSWindowController, NSWindowDelegate {
    static let shared = AgentMonitorWindowController()

    private let model = AgentMonitorModel()
    private let usage = ClaudeUsageModel()

    private init() {
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 420),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false)
        window.title = "Agent Monitor"
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: AgentMonitorView(model: model, usage: usage))
        window.center()
        super.init(window: window)
        window.delegate = self
        usage.openSessions = { [weak model] in Set(model?.sessions.compactMap(\.claudeSessionID) ?? []) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func toggle() {
        if window?.isVisible == true {
            window?.close()
        } else {
            WispTelemetry.featureOpened("agent_monitor")
            model.start()
            usage.start()
            showWindow(nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        model.stop()
        usage.stop()
    }
}

// MARK: - Views

struct AgentMonitorView: View {
    @ObservedObject var model: AgentMonitorModel
    @ObservedObject var usage: ClaudeUsageModel

    var body: some View {
        VStack(spacing: 0) {
            ClaudeTodayBar(usage: usage)
            Divider()
            sessions
        }
        .frame(minWidth: 400, minHeight: 240)
    }

    private var sessions: some View {
        Group {
            if model.sessions.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 28))
                        .foregroundStyle(.tertiary)
                    Text("No agents running")
                        .font(.headline)
                    Text("Terminals running Claude Code, Codex, Gemini or Aider show up here.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(model.sessions) { session in
                    AgentRow(
                        session: session,
                        usage: session.claudeSessionID.flatMap { usage.snapshot?.sessions[$0] }
                    ) { model.focus(session) }
                }
                .listStyle(.inset)
            }
        }
    }
}

private struct AgentRow: View {
    let session: AgentSession
    let usage: ClaudeUsageSnapshot.Session?
    let onFocus: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            statusIcon
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(session.title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    if let workspace = session.workspace {
                        TabIcon(icon: workspace.icon)
                        Text(workspace.name)
                        Text("·")
                    }
                    if let directory = session.directory {
                        Text((directory as NSString).lastPathComponent)
                    }
                    if let branch = session.branch {
                        Text("· \(branch)")
                    }
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer()

            if let usage { ClaudeContextMeter(session: usage) }

            VStack(alignment: .trailing, spacing: 2) {
                Text(session.status.label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(session.status.color)
                if let since = session.runningSince {
                    Text(Date().timeIntervalSince(since).compactDuration)
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }

            Button("Go", action: onFocus)
                .controlSize(.small)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onFocus)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch session.status {
        case .working:
            ProgressView().controlSize(.small)
        case .needsInput:
            Image(systemName: "bell.badge.fill").foregroundStyle(.orange)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .idle:
            Image(systemName: "pause.circle").foregroundStyle(.secondary)
        }
    }
}
