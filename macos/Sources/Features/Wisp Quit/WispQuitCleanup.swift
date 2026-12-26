import AppKit
import Darwin
import Foundation

/// Processes that Wisp's terminals started and that are still running after
/// their shell exited: a dev server, adb, a Gradle daemon, watchman. macOS
/// reports an app that still has such processes as "Running in Background" after
/// it quits. Quitting asks first, lists them, and ends the ones the user agrees to.
///
/// Every shell Wisp starts gets `GHOSTTY_RESOURCES_DIR` pointing into this app
/// bundle, and so do its children, which is how they are found. Only this
/// bundle's path counts, so the installed Wisp and a debug build don't touch
/// each other. Only orphans count (parent is launchd): a process still under a
/// live shell or a live Claude session is that session's business, and apps
/// (`.app` bundles) are never listed.
enum WispQuitCleanup {
    private static var pendingPIDs: [pid_t] = []

    /// Asks about leftover processes before quitting. Returns nil to carry on
    /// quitting, or `.terminateCancel` if the user chose Cancel.
    static func confirmLeftovers() -> NSApplication.TerminateReply? {
        let found = leftoverProcesses()
        guard !found.isEmpty else {
            pendingPIDs = []
            return nil
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Quit Wisp and end \(found.count) running process\(found.count == 1 ? "" : "es")?"
        alert.informativeText = "These were started in Wisp's terminals and are still running. "
            + "Quitting ends them:\n\n" + summary(of: found)
        alert.addButton(withTitle: "Quit and End Them")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else {
            pendingPIDs = []
            return .terminateCancel
        }
        pendingPIDs = found
        return nil
    }

    /// Ends the processes the user agreed to end. Runs as Wisp quits.
    static func endConfirmedLeftovers() {
        let pids = pendingPIDs
        pendingPIDs = []
        guard !pids.isEmpty else { return }
        for pid in pids { kill(pid, SIGTERM) }
        usleep(300_000)
        for pid in pids where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }

    /// Orphaned processes, other than Wisp itself, whose environment came from this app.
    static func leftoverProcesses() -> [pid_t] {
        let marker = environmentMarker()
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: capacity + 32)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride)))
        return pids.prefix(max(count, 0)).filter { pid in
            pid > 0 && pid != getpid()
                && parentPID(pid) == 1
                && isNotApp(pid)
                && hasMarker(pid: pid, marker)
        }
    }

    // MARK: Lookups

    /// The environment entry, with its terminating NUL, as it appears in KERN_PROCARGS2.
    private static func environmentMarker() -> [UInt8] {
        Array(("GHOSTTY_RESOURCES_DIR=" + Bundle.main.bundlePath + "/Contents/Resources/ghostty").utf8) + [0]
    }

    /// Whether a process's arguments and environment contain the marker. The
    /// kernel gives the environment of a process owned by the same user.
    private static func hasMarker(pid: pid_t, _ marker: [UInt8]) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return false }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return false }
        return buffer.firstRange(of: marker) != nil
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

    private static func isNotApp(_ pid: pid_t) -> Bool {
        !(executablePath(pid)?.contains(".app/Contents/") ?? false)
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
