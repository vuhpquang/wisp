import AppKit
import Combine
import IOKit.pwr_mgt
import SwiftUI

/// When Wisp keeps the Mac from going to sleep on its own.
enum KeepAwakeMode: String, CaseIterable, Identifiable {
    case off
    /// While a coding agent is working (not while it waits for you).
    case agents
    /// While an agent works or a command runs in a terminal.
    case jobs
    /// Until it is turned off, or Wisp quits.
    case on

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: "Off"
        case .agents: "While Agents Work"
        case .jobs: "While Agents or Commands Run"
        case .on: "Until Turned Off"
        }
    }

    /// Whether the mode depends on what the terminals are doing.
    var followsWork: Bool { self == .agents || self == .jobs }
}

/// Something that keeps the Mac awake: a working agent or a running command.
struct KeepAwakeWork: Identifiable, Equatable {
    enum Kind { case agent, command }

    let id: String
    let kind: Kind
    let title: String
    let folder: String?

    var symbol: String { kind == .agent ? "sparkles" : "terminal" }
}

/// Decides whether to hold the Mac awake. Pure, so it can be tested.
struct KeepAwakePolicy {
    /// Agents pause for a moment between steps, so the Mac is let go only
    /// after this long without any work.
    static let linger: TimeInterval = 30

    private(set) var lastWork: Date?

    mutating func shouldHold(mode: KeepAwakeMode, hasWork: Bool, now: Date) -> Bool {
        guard mode.followsWork else {
            lastWork = nil
            return mode == .on
        }
        if hasWork {
            lastWork = now
            return true
        }
        guard let lastWork, now.timeIntervalSince(lastWork) < Self.linger, now >= lastWork else {
            self.lastWork = nil
            return false
        }
        return true
    }

    /// Programs that sit open waiting for someone to type. They are commands to
    /// the shell, but leaving one open must not keep the Mac awake all night.
    /// Agents are here because their own status says whether they're working.
    private static let interactive: Set<String> = [
        "vim", "nvim", "vi", "view", "nano", "emacs", "hx", "less", "more", "man", "most",
        "top", "htop", "btop", "tmux", "zellij", "screen", "ssh", "mosh", "mosh-client",
        "lazygit", "lazydocker", "tig", "fzf", "k9s", "psql", "sqlite3", "mysql", "redis-cli",
        "zsh", "bash", "fish", "sh", "login",
        "claude", "codex", "gemini", "aider", "opencode", "cursor-agent", "amp", "copilot",
    ]

    /// Whether a running program counts as a command to wait for.
    static func isJob(arguments: [String]) -> Bool {
        guard let first = arguments.first, !first.isEmpty else { return true }
        // Login shells are named "-zsh".
        let name = (first as NSString).lastPathComponent.drop { $0 == "-" }
        guard interactive.contains(String(name)) else { return true }
        // `bash build.sh` is a job, a bare `bash` is not.
        return ["zsh", "bash", "fish", "sh"].contains(String(name))
            && arguments.dropFirst().contains { !$0.hasPrefix("-") || $0 == "-c" }
    }
}

/// A macOS power assertion that stops idle sleep. The display may still turn
/// off. macOS drops it by itself if Wisp quits or crashes.
final class SleepAssertion {
    private var id: IOPMAssertionID?

    var isHeld: Bool { id != nil }

    @discardableResult
    func hold(_ reason: String) -> Bool {
        guard id == nil else { return true }
        var new = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &new)
        guard result == kIOReturnSuccess else { return false }
        id = new
        return true
    }

    func release() {
        guard let id else { return }
        IOPMAssertionRelease(id)
        self.id = nil
    }

    deinit { release() }
}

/// Keeps the Mac awake while terminals work, and shows a pill while it does.
///
/// Nothing runs while it is off or on for good. The modes that follow work look
/// at the terminals every 20 seconds and when a command starts or ends; idle
/// sleep takes at least a minute, so that is often enough.
final class KeepAwake: ObservableObject {
    static let shared = KeepAwake()

    private static let modeKey = "WispKeepAwakeMode"
    private static let interval: TimeInterval = 20
    private static let pill = PillCenter.Category(name: "wisp-keep-awake", priority: .low)

    @Published var mode: KeepAwakeMode {
        didSet {
            guard mode != oldValue else { return }
            // "Until Turned Off" isn't remembered: one that was forgotten
            // would otherwise drain the battery again after the next launch.
            UserDefaults.ghostty.set((mode == .on ? .off : mode).rawValue, forKey: Self.modeKey)
            if mode != .off { WispTelemetry.featureOpened("keep_awake") }
            modeDidChange()
        }
    }

    /// Whether the Mac is being kept awake right now.
    @Published private(set) var isHolding = false
    /// What keeps it awake.
    @Published private(set) var work: [KeepAwakeWork] = []

    private var policy = KeepAwakePolicy()
    private let assertion = SleepAssertion()
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var pending = false

    private init() {
        mode = UserDefaults.ghostty.string(forKey: Self.modeKey).flatMap(KeepAwakeMode.init) ?? .off
    }

    /// Called once at launch.
    func start() {
        guard observers.isEmpty else { return }
        KeepAwakeMenuController.shared.install()
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .tabCommandStateDidChange, object: nil, queue: .main) { [weak self] _ in
                self?.evaluateSoon()
            },
            center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                self?.assertion.release()
            },
        ]
        modeDidChange()
    }

    private func modeDidChange() {
        timer?.invalidate()
        timer = nil
        if mode.followsWork {
            let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in self?.evaluate() }
            timer.tolerance = 5
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        evaluate()
    }

    /// Several commands can start or end together, so look once.
    private func evaluateSoon() {
        guard mode.followsWork, !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.pending = false
            self?.evaluate()
        }
    }

    private func evaluate() {
        let found = mode.followsWork ? Self.currentWork(includingCommands: mode == .jobs) : []
        let hold = policy.shouldHold(mode: mode, hasWork: !found.isEmpty, now: Date())
        if hold { assertion.hold("Wisp: \(mode == .on ? "kept awake" : "terminals are working")") } else { assertion.release() }

        if found != work { work = found }
        guard assertion.isHeld != isHolding else { return }
        isHolding = assertion.isHeld
        updatePill()
    }

    private func updatePill() {
        MainActor.assumeIsolated {
            guard let center = (NSApp.delegate as? AppDelegate)?.pillCenter else { return }
            guard isHolding else {
                center.withdraw(Self.pill)
                return
            }
            center.post(PillContent(
                text: "Awake",
                tint: Color.primary.opacity(0.12),
                icon: AnyView(Image(systemName: "cup.and.saucer.fill").font(.system(size: 10))),
                popover: AnyView(KeepAwakePopover())), category: Self.pill)
        }
    }

    // MARK: Finding work

    private static func currentWork(includingCommands: Bool) -> [KeepAwakeWork] {
        var found: [KeepAwakeWork] = []
        for controller in TerminalController.all {
            for surface in controller.surfaceTree {
                if let item = work(in: surface, includingCommands: includingCommands) { found.append(item) }
            }
        }
        for canvas in SuperNodeController.shared.openCanvases {
            for case let node as SuperNodeTerminalView in canvas.nodeViews {
                if node.agentState?.phase == .working {
                    found.append(KeepAwakeWork(
                        id: node.item.id.uuidString, kind: .agent, title: node.displayTitle,
                        folder: node.directory.map { ($0 as NSString).lastPathComponent }))
                } else if node.agentState == nil,
                          let item = work(in: node.surface, includingCommands: includingCommands) {
                    found.append(item)
                }
            }
            if canvas.chat.isRunning {
                found.append(KeepAwakeWork(
                    id: "chat-" + canvas.projectID.uuidString, kind: .agent, title: "Canvas Assistant", folder: nil))
            }
        }
        return found
    }

    private static func work(in surface: Ghostty.SurfaceView, includingCommands: Bool) -> KeepAwakeWork? {
        func item(_ kind: KeepAwakeWork.Kind) -> KeepAwakeWork {
            // Without the spinner in front, which changes all the time.
            let title = surface.title.drop { !$0.isLetter && !$0.isNumber && $0 != "~" && $0 != "/" && $0 != "." }
            return KeepAwakeWork(
                id: surface.id.uuidString,
                kind: kind,
                title: title.isEmpty ? "Terminal" : String(title),
                folder: surface.pwd.map { ($0 as NSString).lastPathComponent })
        }

        if let status = AgentMonitorModel.agentStatus(of: surface) {
            return status == .working ? item(.agent) : nil
        }
        guard includingCommands, case .running = TabCommandTracker.shared.state(of: surface) else { return nil }
        let foreground = MainActor.assumeIsolated { surface.surfaceModel?.foregroundPID }
        if let foreground, foreground > 0, let process = ProcArgs.read(pid_t(foreground)),
           !KeepAwakePolicy.isJob(arguments: process.arguments) {
            return nil
        }
        return item(.command)
    }
}

// MARK: - Views

/// Shown when the "Awake" pill is clicked: what keeps the Mac awake, and the mode.
struct KeepAwakePopover: View {
    @ObservedObject private var keepAwake = KeepAwake.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Keeping the Mac Awake")
                .font(.headline)

            if !keepAwake.work.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(keepAwake.work.prefix(6)) { item in
                        HStack(spacing: 6) {
                            Image(systemName: item.symbol)
                                .foregroundStyle(.secondary)
                                .frame(width: 14)
                            Text(item.title)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 8)
                            if let folder = item.folder {
                                Text(folder)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    if keepAwake.work.count > 6 {
                        Text("\(keepAwake.work.count - 6) more")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 12))
            }

            Picker("Keep awake", selection: $keepAwake.mode) {
                ForEach(KeepAwakeMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
        }
        .padding(14)
        .frame(width: 280, alignment: .leading)
    }
}

/// The Keep Awake choices, for the sidebar's menus.
struct KeepAwakeMenu: View {
    @ObservedObject private var keepAwake = KeepAwake.shared

    var body: some View {
        Picker("Keep Awake", selection: $keepAwake.mode) {
            ForEach(KeepAwakeMode.allCases) { Text($0.title).tag($0) }
        }
    }
}

// MARK: - Menu

/// Window > Keep Awake, with a check mark at the current choice.
final class KeepAwakeMenuController: NSObject, NSMenuItemValidation {
    static let shared = KeepAwakeMenuController()

    func install() {
        guard let menu = NSApp.mainMenu?.item(withTitle: "Window")?.submenu else { return }
        let submenu = NSMenu(title: "Keep Awake")
        for mode in KeepAwakeMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            submenu.addItem(item)
        }
        let item = NSMenuItem(title: "Keep Awake", action: nil, keyEquivalent: "")
        item.setImageIfDesired(systemSymbolName: "cup.and.saucer")
        item.submenu = submenu
        let index = menu.indexOfItem(withTitle: "Process Monitor")
        menu.insertItem(item, at: index < 0 ? 0 : index + 1)
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let mode = (sender.representedObject as? String).flatMap(KeepAwakeMode.init) else { return }
        KeepAwake.shared.mode = mode
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.state = item.representedObject as? String == KeepAwake.shared.mode.rawValue ? .on : .off
        return true
    }
}
