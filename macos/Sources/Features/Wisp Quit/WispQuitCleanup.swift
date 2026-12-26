import AppKit
import Darwin
import Foundation

/// Jobs that Wisp's terminals started and that are still running when Wisp
/// quits: dev servers, watchers, daemons, agents. Quitting asks first, lists
/// them, and ends the ones the user agrees to. macOS reports an app that still
/// has such processes as "Running in Background" after it quits.
///
/// The jobs are found through the process tree: everything under Wisp itself,
/// except the shells (`login`, zsh, bash…), which Ghostty already handles. Apps
/// (`.app` bundles) are never listed.
enum WispQuitCleanup {
    /// A job the user agreed to end, identified by pid and start time. A pid
    /// alone can be reused by another process while we wait, so every signal
    /// checks that the start time still matches.
    private struct Job {
        let pid: pid_t
        let started: timeval
    }

    private static var pendingJobs: [Job] = []

    /// Shells and login processes: Ghostty's own quit prompt covers them.
    private static let shellNames: Set<String> = ["login", "zsh", "bash", "sh", "fish", "dash", "tcsh"]

    /// Asks about running jobs before quitting. Returns nil to carry on quitting,
    /// or `.terminateCancel` if the user chose Cancel.
    static func confirmLeftovers() -> NSApplication.TerminateReply? {
        let found = runningJobs()
        guard !found.isEmpty else {
            pendingJobs = []
            return nil
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Quit Wisp and end \(found.count) running job\(found.count == 1 ? "" : "s")?"
        alert.informativeText = "These were started in Wisp's terminals and are still running. "
            + "Quitting ends them:\n\n" + summary(of: found)
        alert.addButton(withTitle: "Quit and End Them")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else {
            pendingJobs = []
            return .terminateCancel
        }
        pendingJobs = found.compactMap(identify)
        return nil
    }

    /// Ends the jobs the user agreed to end. Runs as Wisp quits. Each signal is
    /// sent only if the pid still belongs to the job the user saw in the list.
    static func endConfirmedLeftovers() {
        let jobs = pendingJobs
        pendingJobs = []
        guard !jobs.isEmpty else { return }
        for job in jobs where isSameJob(job) { kill(job.pid, SIGTERM) }
        usleep(300_000)
        // A job that has exited no longer has a start time, so isSameJob is false for it.
        for job in jobs where isSameJob(job) { kill(job.pid, SIGKILL) }
    }

    private static func identify(_ pid: pid_t) -> Job? {
        guard let started = startTime(pid) else { return nil }
        return Job(pid: pid, started: started)
    }

    private static func isSameJob(_ job: Job) -> Bool {
        guard let now = startTime(job.pid) else { return false }
        return now.tv_sec == job.started.tv_sec && now.tv_usec == job.started.tv_usec
    }

    private static func startTime(_ pid: pid_t) -> timeval? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_proc.p_starttime
    }

    /// The jobs under Wisp's process, excluding shells and apps.
    static func runningJobs() -> [pid_t] {
        var children: [pid_t: [pid_t]] = [:]
        for (pid, parent) in allProcesses() {
            children[parent, default: []].append(pid)
        }

        var found: [pid_t] = []
        var queue = children[getpid()] ?? []
        var seen: Set<pid_t> = []
        while let pid = queue.popLast() {
            guard seen.insert(pid).inserted else { continue }
            queue += children[pid] ?? []
            if isJob(pid) { found.append(pid) }
        }
        return found
    }

    // MARK: Lookups

    /// Every process as (pid, parent pid).
    private static func allProcesses() -> [(pid_t, pid_t)] {
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: capacity + 32)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride)))
        return pids.prefix(max(count, 0)).compactMap { pid in
            guard pid > 0, let parent = parentPID(pid) else { return nil }
            return (pid, parent)
        }
    }

    /// Whether a process is a job: not Wisp, not a shell, not an app.
    private static func isJob(_ pid: pid_t) -> Bool {
        guard pid != getpid(), let path = executablePath(pid) else { return false }
        let name = (path as NSString).lastPathComponent
        return !shellNames.contains(name) && !path.contains(".app/Contents/")
    }

    private static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// One line per program, with a count, for the dialog.
    private static func summary(of pids: [pid_t]) -> String {
        var counts: [String: Int] = [:]
        for pid in pids {
            let name = executablePath(pid).map { ($0 as NSString).lastPathComponent } ?? "process \(pid)"
            counts[name, default: 0] += 1
        }
        let lines = counts.sorted { $0.key < $1.key }.map { name, count in
            count > 1 ? "\(name) × \(count)" : name
        }
        let shown = lines.prefix(12).joined(separator: "\n")
        return lines.count > 12 ? shown + "\n… and \(lines.count - 12) more" : shown
    }
}
