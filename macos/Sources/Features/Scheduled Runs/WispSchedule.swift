import Foundation

/// A saved command or Claude prompt that Wisp runs in a terminal tab at set times.
struct WispSchedule: Codable, Identifiable, Equatable {
    enum Kind: String, Codable, CaseIterable { case command, prompt }

    /// What to do about a time that passed while the Mac slept or Wisp was closed.
    enum Missed: String, Codable, CaseIterable {
        case skip
        /// Run once when the Mac wakes or Wisp opens, however many times passed.
        case runOnce
    }

    struct Timing: Codable, Equatable {
        enum Repeat: String, Codable, CaseIterable { case days, interval }

        var repeats: Repeat = .days
        var hour = 9
        var minute = 0
        /// Calendar weekday numbers, 1 = Sunday.
        var weekdays: Set<Int> = Set(1...7)
        var everyMinutes = 60
        /// The time intervals are counted from.
        var anchor = Date()
    }

    /// What happened at the last time.
    struct LastRun: Codable, Equatable {
        enum Outcome: String, Codable {
            case started, finished, skippedRunning, skippedMissed, failed
        }

        var at: Date
        var outcome: Outcome
        var exitCode: Int?
        var note: String?
    }

    var id = UUID()
    var name = ""
    var kind: Kind = .command
    /// The command line, or the prompt.
    var text = ""
    /// How a prompt is run. `-p` prints the answer and ends, so the next run can start.
    var claudeCommand = Self.defaultClaudeCommand
    var directory = "~"
    var timing = Timing()
    var missed: Missed = .skip
    var isPaused = false
    var nextRun: Date?
    var lastRun: LastRun?

    static let defaultClaudeCommand = "claude -p"

    // MARK: What it runs

    /// The line typed into the terminal, or nil when there's nothing to run.
    var commandLine: String? {
        switch kind {
        case .command:
            let line = Self.typeable(text, keepsLines: false)
            return line.isEmpty ? nil : line
        case .prompt:
            let prompt = Self.typeable(text, keepsLines: true)
            let command = Self.typeable(claudeCommand, keepsLines: false)
            guard !prompt.isEmpty, !command.isEmpty else { return nil }
            // A prompt that starts with a dash must not be read as a flag.
            return command + (prompt.hasPrefix("-") ? " -- " : " ") + SuperNodeHooks.shellQuote(prompt)
        }
    }

    /// Text that is safe to type into a shell: control characters would press
    /// keys (a tab completes, ⌃C cancels), so they are removed.
    private static func typeable(_ text: String, keepsLines: Bool) -> String {
        let unified = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var scalars = String.UnicodeScalarView()
        for scalar in unified.unicodeScalars {
            if scalar == "\n" {
                scalars.append(keepsLines ? "\n" : " ")
            } else if scalar == "\t" {
                scalars.append(" ")
            } else if scalar.properties.generalCategory != .control {
                scalars.append(scalar)
            }
        }
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the user typed a flag that lets an agent act without asking.
    /// Wisp never adds one; the list marks schedules that have one.
    var skipsPermissions: Bool {
        let typed = (kind == .prompt ? claudeCommand : text).lowercased()
        return ["--dangerously-skip-permissions", "bypasspermissions", "--dangerously-bypass-approvals-and-sandbox", "--yolo"]
            .contains { typed.contains($0) }
    }

    var expandedDirectory: String { (directory as NSString).expandingTildeInPath }

    // MARK: When it runs

    /// The first time after `date`, or nil when no weekday is chosen.
    func next(after date: Date, calendar: Calendar = .current) -> Date? {
        switch timing.repeats {
        case .interval:
            let interval = TimeInterval(max(1, timing.everyMinutes) * 60)
            guard date >= timing.anchor else { return timing.anchor.addingTimeInterval(interval) }
            let passed = (date.timeIntervalSince(timing.anchor) / interval).rounded(.down)
            return timing.anchor.addingTimeInterval((passed + 1) * interval)
        case .days:
            return timing.weekdays.compactMap { weekday in
                calendar.nextDate(
                    after: date,
                    matching: DateComponents(hour: timing.hour, minute: timing.minute, second: 0, weekday: weekday),
                    // A time that doesn't exist that day (clocks go forward) runs at the next one that does.
                    matchingPolicy: .nextTime)
            }.min()
        }
    }

    /// Starts counting again from now, when it is created, changed or resumed.
    mutating func rearm(now: Date, calendar: Calendar = .current) {
        if timing.repeats == .interval { timing.anchor = now }
        nextRun = isPaused ? nil : next(after: now, calendar: calendar)
    }

    enum Decision: Equatable {
        case wait, run, skipMissed, skipRunning
    }

    /// A run that starts this late still counts as on time.
    static let grace: TimeInterval = 120

    /// What to do now. A schedule never runs twice at once: while the last run
    /// is still going, its next time is skipped, not queued.
    func decide(now: Date, isRunning: Bool) -> Decision {
        guard !isPaused, let due = nextRun, now >= due else { return .wait }
        if isRunning { return .skipRunning }
        if now.timeIntervalSince(due) > Self.grace, missed == .skip { return .skipMissed }
        return .run
    }

    // MARK: Text

    func timingText(calendar: Calendar = .current, locale: Locale = .current) -> String {
        switch timing.repeats {
        case .interval:
            return Self.intervalText(timing.everyMinutes)
        case .days:
            var components = DateComponents()
            components.hour = timing.hour
            components.minute = timing.minute
            let time = calendar.date(from: components).map { date in
                var style = Date.FormatStyle.dateTime.hour().minute().locale(locale)
                style.timeZone = calendar.timeZone
                return date.formatted(style)
            } ?? ""
            return "\(daysText(calendar: calendar)) at \(time)"
        }
    }

    static func intervalText(_ minutes: Int) -> String {
        if minutes == 60 { return "Every hour" }
        return minutes % 60 == 0 ? "Every \(minutes / 60) hours" : "Every \(minutes) minutes"
    }

    private func daysText(calendar: Calendar) -> String {
        switch timing.weekdays {
        case Set(1...7): return "Every day"
        case Set(2...6): return "Weekdays"
        case [1, 7]: return "Weekends"
        case []: return "Never"
        default:
            let order = (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 + 1 }
            return order.filter(timing.weekdays.contains).map { calendar.shortWeekdaySymbols[$0 - 1] }.joined(separator: ", ")
        }
    }
}

/// The saved schedules. A file of its own that only this user can read,
/// since commands may name private things.
struct ScheduleFile {
    let url: URL

    /// Debug builds have their own file, so testing never runs the owner's schedules twice.
    static var standard: ScheduleFile {
        #if DEBUG
        let name = "schedules-debug.json"
        #else
        let name = "schedules.json"
        #endif
        return ScheduleFile(url: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Wisp/\(name)"))
    }

    /// Nil when there is a file that can't be read, so it isn't overwritten.
    func load() -> [WispSchedule]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode([WispSchedule].self, from: data)
    }

    func save(_ schedules: [WispSchedule]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(schedules).write(to: url, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
