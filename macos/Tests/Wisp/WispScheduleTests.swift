import Foundation
import Testing
@testable import Ghostty

@Suite
struct WispScheduleTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Ho_Chi_Minh")!
        return calendar
    }

    private func date(_ text: String, _ calendar: Calendar) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    private func daily(_ hour: Int, days: Set<Int> = Set(1...7)) -> WispSchedule {
        var schedule = WispSchedule(name: "Test", text: "true")
        schedule.timing.hour = hour
        schedule.timing.weekdays = days
        return schedule
    }

    // MARK: Times

    @Test func dailyRunsTodayOrTomorrow() {
        let schedule = daily(9)
        #expect(schedule.next(after: date("2026-12-29 08:00", calendar), calendar: calendar) == date("2026-12-29 09:00", calendar))
        // Strictly after: the run at 09:00 is followed by tomorrow's.
        #expect(schedule.next(after: date("2026-12-29 09:00", calendar), calendar: calendar) == date("2026-12-30 09:00", calendar))
    }

    @Test func weekdaysSkipTheWeekend() {
        // 2027-01-01 is a Friday.
        let schedule = daily(9, days: Set(2...6))
        #expect(schedule.next(after: date("2027-01-01 10:00", calendar), calendar: calendar) == date("2027-01-04 09:00", calendar))
        #expect(daily(9, days: []).next(after: Date(), calendar: calendar) == nil)
    }

    @Test func aTimeThatDoesNotExistRunsAtTheNextOneThatDoes() {
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        var schedule = daily(2)
        schedule.timing.minute = 30
        // Clocks go from 02:00 to 03:00 on 2027-03-14.
        #expect(schedule.next(after: date("2027-03-14 01:00", newYork), calendar: newYork) == date("2027-03-14 03:00", newYork))
    }

    @Test func intervalsCountFromTheAnchor() {
        var schedule = WispSchedule(name: "Test", text: "true")
        schedule.timing.repeats = .interval
        schedule.timing.everyMinutes = 30
        schedule.timing.anchor = date("2026-12-29 08:10", calendar)
        #expect(schedule.next(after: date("2026-12-29 08:10", calendar)) == date("2026-12-29 08:40", calendar))
        // After a long sleep there is one next time, not a backlog.
        #expect(schedule.next(after: date("2026-12-29 13:00", calendar)) == date("2026-12-29 13:10", calendar))
    }

    @Test func pausingClearsTheNextTimeAndResumingStartsOver() {
        let now = date("2026-12-29 08:00", calendar)
        var schedule = daily(9)
        schedule.isPaused = true
        schedule.rearm(now: now, calendar: calendar)
        #expect(schedule.nextRun == nil)
        #expect(schedule.decide(now: now + 86_400, isRunning: false) == .wait)
        schedule.isPaused = false
        schedule.rearm(now: now, calendar: calendar)
        #expect(schedule.nextRun == date("2026-12-29 09:00", calendar))
    }

    // MARK: Decisions

    @Test func runsOnTimeAndWaitsBefore() {
        var schedule = daily(9)
        let due = date("2026-12-29 09:00", calendar)
        schedule.nextRun = due
        #expect(schedule.decide(now: due - 1, isRunning: false) == .wait)
        #expect(schedule.decide(now: due, isRunning: false) == .run)
        #expect(schedule.decide(now: due + 60, isRunning: false) == .run)
    }

    @Test func neverRunsTwiceAtOnce() {
        var schedule = daily(9)
        schedule.missed = .runOnce
        schedule.nextRun = date("2026-12-29 09:00", calendar)
        #expect(schedule.decide(now: schedule.nextRun!, isRunning: true) == .skipRunning)
        #expect(schedule.decide(now: schedule.nextRun! + 7200, isRunning: true) == .skipRunning)
    }

    @Test func missedTimesFollowTheRule() {
        var schedule = daily(9)
        schedule.nextRun = date("2026-12-29 09:00", calendar)
        let woke = date("2026-12-29 11:00", calendar)
        #expect(schedule.missed == .skip)
        #expect(schedule.decide(now: woke, isRunning: false) == .skipMissed)
        schedule.missed = .runOnce
        #expect(schedule.decide(now: woke, isRunning: false) == .run)
    }

    // MARK: Commands

    @Test func promptsAreQuotedAndGetNoFlagsOfTheirOwn() {
        var schedule = WispSchedule(name: "Test", kind: .prompt, text: "What's new?\nBe short; $(rm -rf x)")
        #expect(schedule.commandLine == "claude -p 'What'\\''s new?\nBe short; $(rm -rf x)'")
        #expect(!schedule.skipsPermissions)
        schedule.text = "--help me"
        #expect(schedule.commandLine == "claude -p -- '--help me'")
        schedule.claudeCommand = "claude -p --dangerously-skip-permissions"
        #expect(schedule.skipsPermissions)
    }

    @Test func typedTextCannotPressKeys() {
        let command = WispSchedule(name: "Test", text: "echo a\u{3}\tb\r\necho c\u{1B}[A")
        #expect(command.commandLine == "echo a b echo c[A")
        #expect(WispSchedule(name: "Test", text: " \n ").commandLine == nil)
        #expect(WispSchedule(name: "Test", kind: .prompt, text: "").commandLine == nil)
    }

    @Test func describesItsTimes() {
        let locale = Locale(identifier: "en_GB")
        #expect(daily(9).timingText(calendar: calendar, locale: locale) == "Every day at 09:00")
        #expect(daily(18, days: Set(2...6)).timingText(calendar: calendar, locale: locale) == "Weekdays at 18:00")
        #expect(WispSchedule.intervalText(30) == "Every 30 minutes")
        #expect(WispSchedule.intervalText(60) == "Every hour")
        #expect(WispSchedule.intervalText(180) == "Every 3 hours")
    }

    // MARK: File

    @Test func savesPrivatelyAndNeverOverwritesAFileItCannotRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-schedules-\(UUID().uuidString)/schedules.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let file = ScheduleFile(url: url)
        #expect(file.load() == [])

        var schedule = daily(9)
        schedule.timing.anchor = date("2026-12-29 08:00", calendar)
        schedule.nextRun = date("2026-12-29 09:00", calendar)
        schedule.lastRun = .init(at: date("2026-12-28 09:00", calendar), outcome: .finished, exitCode: 0)
        try file.save([schedule])
        #expect(file.load() == [schedule])
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)

        try "not json".write(to: url, atomically: true, encoding: .utf8)
        #expect(file.load() == nil)
    }

    /// Runs the line in a real shell: a quote with a combining accent after it is
    /// one Character in Swift, but still ends a quoted text in the shell.
    @Test func aPromptCannotEndItsQuotes() throws {
        var schedule = WispSchedule(name: "t", kind: .prompt)
        schedule.claudeCommand = "printf %s"
        for prompt in ["it's; echo INJECTED", "it'\u{301}; echo INJECTED; echo '\u{301}", "$(echo INJECTED) `echo INJECTED` \\' ; echo INJECTED"] {
            schedule.text = prompt
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-fc", try #require(schedule.commandLine)]
            process.standardOutput = output
            try process.run()
            let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            #expect(Array(printed.unicodeScalars) == Array(prompt.unicodeScalars))
        }
    }
}
