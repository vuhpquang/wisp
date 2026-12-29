import AppKit
import Combine

/// Runs the saved schedules, each in a terminal tab of its own.
///
/// One timer waits for the next time; with no schedules there is none. A run is
/// typed into a normal shell, so aliases work and the tab stays open with the
/// output. The next run uses the same tab again if nobody used it in between.
final class ScheduleStore: ObservableObject {
    static let shared = ScheduleStore()

    @Published private(set) var schedules: [WispSchedule] = []
    /// Schedules whose last run is still going.
    @Published private(set) var running: Set<UUID> = []
    /// Why the schedules couldn't be read or saved.
    @Published private(set) var fileError: String?

    /// A tab a schedule runs in.
    private final class Run {
        weak var surface: Ghostty.SurfaceView?
        let started = Date()
        /// The shell reported that the command started.
        var sawStart = false
        /// The shell's state after the run ended, to tell whether the tab was used since.
        var finished: TabCommandState?

        init(surface: Ghostty.SurfaceView) { self.surface = surface }
    }

    private let file: ScheduleFile
    private var runs: [UUID: Run] = [:]
    private var timer: Timer?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var isStarted = false

    /// Time for windows to come back after launch, and for the network after sleep.
    private static let settle: TimeInterval = 10

    private init(file: ScheduleFile = .standard) {
        self.file = file
    }

    /// Called once at launch.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        ScheduledRunsWindowController.installMenuItem()
        if let saved = file.load() {
            schedules = saved
        } else {
            fileError = "The saved schedules couldn't be read, so nothing will run. Check \(file.url.path), then restart Wisp."
        }

        func observe(_ center: NotificationCenter, _ name: Notification.Name, _ action: @escaping (Notification) -> Void) {
            observers.append((center, center.addObserver(forName: name, object: nil, queue: .main, using: action)))
        }
        observe(.default, .tabCommandStateDidChange) { [weak self] note in
            guard let surface = note.object as? Ghostty.SurfaceView else { return }
            self?.commandStateDidChange(surface)
        }
        // Timers don't count time asleep, and clock changes move the due times.
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification) { [weak self] _ in self?.checkAfterSettling() }
        observe(.default, .NSSystemClockDidChange) { [weak self] _ in self?.check() }
        observe(.default, .NSSystemTimeZoneDidChange) { [weak self] _ in self?.timeZoneDidChange() }
        checkAfterSettling()
    }

    // MARK: Editing

    func save(_ schedule: WispSchedule) {
        guard fileError == nil else { return }
        var schedule = schedule
        if let index = schedules.firstIndex(where: { $0.id == schedule.id }) {
            let old = schedules[index]
            // Renaming keeps the next time; changing when it runs starts over.
            if old.timing != schedule.timing || old.isPaused != schedule.isPaused || schedule.nextRun == nil {
                schedule.rearm(now: Date())
            }
            schedules[index] = schedule
        } else {
            schedule.rearm(now: Date())
            schedules.append(schedule)
        }
        changed()
    }

    func setPaused(_ id: UUID, _ paused: Bool) {
        guard var schedule = schedules.first(where: { $0.id == id }), schedule.isPaused != paused else { return }
        schedule.isPaused = paused
        save(schedule)
    }

    /// Removes a schedule. A run that is going keeps going in its tab.
    func delete(_ id: UUID) {
        schedules.removeAll { $0.id == id }
        runs[id] = nil
        running.remove(id)
        changed()
    }

    private func changed() {
        persist()
        arm()
    }

    private func persist() {
        guard fileError == nil else { return }
        do {
            try file.save(schedules)
        } catch {
            Ghostty.logger.warning("failed to save schedules: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Waiting

    private func arm() {
        timer?.invalidate()
        timer = nil
        guard let next = schedules.compactMap({ $0.isPaused ? nil : $0.nextRun }).min() else { return }
        let timer = Timer(fire: max(next, Date().addingTimeInterval(0.1)), interval: 0, repeats: false) { [weak self] _ in self?.check() }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func checkAfterSettling() {
        // No run starts before this, so stop the timer that may be overdue.
        timer?.invalidate()
        timer = nil
        guard !schedules.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle) { [weak self] in self?.check() }
    }

    private func timeZoneDidChange() {
        let now = Date()
        for index in schedules.indices where !schedules[index].isPaused && schedules[index].timing.repeats == .days {
            schedules[index].nextRun = schedules[index].next(after: now)
        }
        if !schedules.isEmpty { changed() }
    }

    /// Starts or skips every schedule whose time has come.
    private func check() {
        let now = Date()
        var changed = false
        for index in schedules.indices {
            let schedule = schedules[index]
            let decision = schedule.decide(now: now, isRunning: isRunning(schedule.id))
            guard decision != .wait else { continue }
            changed = true
            schedules[index].nextRun = schedule.next(after: now)
            switch decision {
            case .wait: break
            case .run: schedules[index].lastRun = launch(schedule)
            // The run that is going stays the last run; only note the skipped time.
            case .skipRunning: schedules[index].lastRun = .init(at: now, outcome: .skippedRunning)
            case .skipMissed: schedules[index].lastRun = .init(at: schedule.nextRun ?? now, outcome: .skippedMissed)
            }
        }
        if changed { persist() }
        arm()
    }

    // MARK: Running

    /// Runs a schedule now, without changing its next time.
    func runNow(_ id: UUID) {
        guard let index = schedules.firstIndex(where: { $0.id == id }), !isRunning(id) else { return }
        schedules[index].lastRun = launch(schedules[index])
        persist()
    }

    /// The tab of the last run, if it's still open.
    func tab(of id: UUID) -> Ghostty.SurfaceView? {
        guard let surface = runs[id]?.surface, Self.controller(of: surface) != nil else { return nil }
        return surface
    }

    func showTab(of id: UUID) {
        guard let surface = tab(of: id), let controller = Self.controller(of: surface), let window = controller.window else { return }
        TabWorkspaceStore.shared.activate(TabWorkspaceStore.shared.workspaceID(of: window))
        window.tabGroup?.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
        controller.focusSurface(surface)
    }

    /// Whether the last run is still going. Without shell integration there is
    /// no report of the end, so then the terminal is asked whether it is busy.
    private func isRunning(_ id: UUID) -> Bool {
        guard let run = runs[id], run.finished == nil else {
            running.remove(id)
            return false
        }
        let active: Bool
        if let surface = tab(of: id), !surface.processExited {
            active = run.sawStart || Date().timeIntervalSince(run.started) < 60 || surface.needsConfirmQuit
        } else {
            active = false
        }
        if !active { running.remove(id) }
        return active
    }

    private func commandStateDidChange(_ surface: Ghostty.SurfaceView) {
        guard !runs.isEmpty, let (id, run) = runs.first(where: { $0.value.surface === surface }), run.finished == nil else { return }
        switch TabCommandTracker.shared.state(of: surface) {
        case .running:
            run.sawStart = true
        case .finished(let at, let exitCode, _) where run.sawStart:
            run.finished = TabCommandTracker.shared.state(of: surface)
            running.remove(id)
            guard let index = schedules.firstIndex(where: { $0.id == id }) else { return }
            schedules[index].lastRun = .init(at: at, outcome: .finished, exitCode: exitCode)
            persist()
        default:
            break
        }
    }

    private func launch(_ schedule: WispSchedule) -> WispSchedule.LastRun {
        func failed(_ note: String) -> WispSchedule.LastRun { .init(at: Date(), outcome: .failed, note: note) }
        guard let command = schedule.commandLine else { return failed("Nothing to run") }
        var isDirectory: ObjCBool = false
        let folder = schedule.expandedDirectory
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else {
            return failed("Folder not found")
        }

        if let surface = reusableTab(for: schedule.id, folder: folder) {
            let run = Run(surface: surface)
            // ⌃U first, in case something was typed and not run.
            guard Self.type("\u{15}" + command + "\r", into: surface) else { return failed("Couldn't use its tab") }
            runs[schedule.id] = run
        } else {
            guard let surface = openTab(named: schedule.name, folder: folder, command: command) else {
                return failed("Couldn't open a tab")
            }
            runs[schedule.id] = Run(surface: surface)
        }
        running.insert(schedule.id)
        return .init(at: Date(), outcome: .started)
    }

    /// The tab of the last run, if it is waiting at its prompt in the same
    /// folder and no other command was run in it since.
    private func reusableTab(for id: UUID, folder: String) -> Ghostty.SurfaceView? {
        guard let run = runs[id], let finished = run.finished, let surface = tab(of: id),
              TabCommandTracker.shared.state(of: surface) == finished,
              surface.pwd == folder, !surface.processExited, !surface.needsConfirmQuit else { return nil }
        return surface
    }

    private static func controller(of surface: Ghostty.SurfaceView) -> TerminalController? {
        TerminalController.all.first { $0.surfaceTree.contains { $0 === surface } }
    }

    /// Types text as keys, not as a paste, so Return runs it. Every byte is
    /// escaped, since the action reads its text as a string literal.
    private static func type(_ text: String, into surface: Ghostty.SurfaceView) -> Bool {
        let bytes = text.utf8.map { String(format: "\\x%02x", $0) }.joined()
        return MainActor.assumeIsolated { surface.surfaceModel?.perform(action: "text:" + bytes) } ?? false
    }

    /// Opens a tab behind the current one: a scheduled run must not take the
    /// keyboard from what the user is typing.
    private func openTab(named name: String, folder: String, command: String) -> Ghostty.SurfaceView? {
        guard let ghostty = (NSApp.delegate as? AppDelegate)?.ghostty else { return nil }
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = folder
        config.initialInput = command + "\n"

        let controller: TerminalController
        if let parent = TerminalController.preferredParent?.window, parent.tabbingMode != .disallowed {
            controller = TerminalController(ghostty, withBaseConfig: config)
            guard let window = controller.window else { return nil }
            let selected = parent.tabGroup?.selectedWindow ?? parent
            guard (parent.tabGroup?.windows.last ?? parent).addTabbedWindowSafely(window, ordered: .above) else { return nil }
            if parent.tabGroup?.selectedWindow !== selected { parent.tabGroup?.selectedWindow = selected }
            DispatchQueue.main.async { controller.relabelTabs() }
        } else {
            controller = TerminalController.newWindow(ghostty, withBaseConfig: config)
        }
        controller.titleOverride = name
        return controller.surfaceTree.first
    }
}
