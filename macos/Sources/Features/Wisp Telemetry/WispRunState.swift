import Foundation

/// Knows whether the previous run of Wisp ended cleanly. A flag is set at launch and cleared when Wisp
/// quits normally; finding it still set means the last run crashed or was killed (force quit, SIGKILL,
/// power loss). Then the crash report macOS wrote, if any, says how.
///
/// Used by telemetry (`app_crashed`) and by the tab history (tabs open when Wisp died are offered in
/// Recently Closed).
final class WispRunState {
    static let shared = WispRunState(defaults: .ghostty)

    static let activeKey = "WispRunActive"
    static let startedKey = "WispRunStarted"
    static let versionKey = "WispRunVersion"

    /// How the previous run ended, set by `begin`. nil = it quit normally (or this is the first run).
    private(set) var previousRunEnded: Ending?

    struct Ending: Equatable {
        /// When the previous run started.
        var started: Date?
        var version: String?
        /// The crash report macOS wrote, nil when there is none (killed, force quit, power loss).
        var crash: WispCrashReport?
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// Call once at launch, before anything reads `previousRunEnded`.
    func begin(version: String, now: Date = Date(), reportsFolder: URL = WispCrashReport.defaultFolder) {
        if defaults.bool(forKey: Self.activeKey) {
            let started = defaults.object(forKey: Self.startedKey) as? Date
            previousRunEnded = Ending(
                started: started,
                version: defaults.string(forKey: Self.versionKey),
                crash: WispCrashReport.newest(in: reportsFolder, since: started ?? .distantPast))
        }
        defaults.set(true, forKey: Self.activeKey)
        defaults.set(now, forKey: Self.startedKey)
        defaults.set(version, forKey: Self.versionKey)
    }

    /// Call when Wisp quits normally.
    func end() {
        defaults.set(false, forKey: Self.activeKey)
    }
}

/// The parts of a macOS crash report (`.ips`) that telemetry sends: the exception, signal and the
/// symbol that crashed. Never paths, arguments or anything the user typed.
struct WispCrashReport: Equatable {
    var exception: String?
    var signal: String?
    /// The top frame of the crashed thread that has a symbol, e.g. "Surface.childExited".
    var frame: String?
    var version: String?
    var date: Date

    static var defaultFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
    }

    /// The newest Wisp crash report in `folder` written after `since`.
    static func newest(in folder: URL, since: Date) -> WispCrashReport? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let candidates = files
            .filter { $0.pathExtension == "ips" && isWispReportName($0.lastPathComponent) }
            .compactMap { url -> (URL, Date)? in
                guard let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate, date > since else { return nil }
                return (url, date)
            }
            .sorted { $0.1 > $1.1 }
        for (url, date) in candidates {
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  let report = parse(text, date: date) else { continue }
            return report
        }
        return nil
    }

    /// The binary is `ghostty` inside Wisp.app; older reports may say Wisp.
    static func isWispReportName(_ name: String) -> Bool {
        name.hasPrefix("ghostty-") || name.hasPrefix("ghostty_") || name.hasPrefix("Wisp-") || name.hasPrefix("Wisp_")
    }

    /// An `.ips` file is a one-line JSON header followed by a JSON body. Only reports of Wisp's bundle
    /// are accepted (upstream Ghostty uses the same binary name).
    static func parse(_ text: String, date: Date) -> WispCrashReport? {
        guard let newline = text.firstIndex(of: "\n"),
              let header = json(String(text[..<newline])),
              let bundleID = header["bundleID"] as? String,
              bundleID.hasPrefix("com.vuhpquang.wisp") else { return nil }
        let body = json(String(text[text.index(after: newline)...])) ?? [:]

        let exception = body["exception"] as? [String: Any]
        var frame: String?
        if let threads = body["threads"] as? [[String: Any]] {
            let crashed = (body["faultingThread"] as? Int).flatMap { threads.indices.contains($0) ? threads[$0] : nil }
                ?? threads.first { ($0["triggered"] as? Bool) == true }
            let frames = crashed?["frames"] as? [[String: Any]] ?? []
            frame = frames.lazy.compactMap { $0["symbol"] as? String }.first
        }

        return WispCrashReport(
            exception: exception?["type"] as? String,
            signal: exception?["signal"] as? String,
            frame: frame,
            version: header["app_version"] as? String,
            date: date)
    }

    private static func json(_ string: String) -> [String: Any]? {
        guard let data = string.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

extension WispTelemetry {
    /// `app_crashed` for a previous run that didn't quit normally: `kind` is `crash` when macOS wrote
    /// a crash report, `unclean_exit` otherwise (killed, force quit, power loss).
    func recordPreviousRunEnding(_ ending: WispRunState.Ending, now: Date = Date()) {
        var props: [String: WispTelemetryValue] = [:]
        if let crash = ending.crash {
            props["kind"] = .string("crash")
            if let exception = crash.exception { props["exception"] = .string(exception) }
            if let signal = crash.signal { props["signal"] = .string(signal) }
            if let frame = crash.frame { props["frame"] = .string(frame) }
        } else {
            props["kind"] = .string("unclean_exit")
        }
        if let version = ending.crash?.version ?? ending.version { props["crashedVersion"] = .string(version) }
        if let started = ending.started {
            let end = ending.crash?.date ?? now
            props["uptimeMin"] = .int(max(0, Int(end.timeIntervalSince(started) / 60)))
        }
        track("app_crashed", props)
    }
}
