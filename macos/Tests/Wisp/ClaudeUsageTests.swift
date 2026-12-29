import Foundation
import Testing
@testable import Ghostty

@Suite
struct ClaudeUsageTests {
    private static func line(
        id: String, session: String = "s1", at time: String, input: Int = 10, write: Int = 100,
        read: Int = 1000, output: Int = 5, sidechain: Bool = false, model: String = "claude-opus-5-6"
    ) -> String {
        """
        {"type":"assistant","timestamp":"\(time)","sessionId":"\(session)","isSidechain":\(sidechain),"message":{"id":"\(id)","model":"\(model)","usage":{"input_tokens":\(input),"cache_creation_input_tokens":\(write),"cache_read_input_tokens":\(read),"output_tokens":\(output)}}}
        """
    }

    /// Noon UTC on 2026-12-29.
    private static let now = Date(timeIntervalSince1970: 1_798_545_600)

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// A projects folder with one transcript, last changed at `now`.
    private static func folder(_ files: [String: [String]], modified: Date = now) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-usage-\(UUID().uuidString)")
        for (path, lines) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        return root
    }

    @Test func parsesAReplyAndSkipsOtherLines() {
        let record = ClaudeUsageRecord.parse(Data(Self.line(id: "m1", at: "2026-12-29T10:00:00.000Z").utf8))
        #expect(record?.tokens == ClaudeTokens(input: 10, cacheWrite: 100, cacheRead: 1000, output: 5))
        #expect(record?.tokens.context == 1110)
        #expect(ClaudeUsageRecord.parse(Data(#"{"type":"user","message":{"content":"\"usage\":{"}}"#.utf8)) == nil)
        #expect(ClaudeUsageRecord.parse(Data("not json \"usage\":{".utf8)) == nil)
    }

    @Test func aReplyWrittenInSeveralLinesCountsOnce() {
        var tally = ClaudeUsageTally()
        for output in [1, 40, 40] {
            tally.add(ClaudeUsageRecord.parse(Data(Self.line(id: "m1", at: "2026-12-29T10:00:00.000Z", output: output).utf8))!)
        }
        #expect(tally.result().today == ClaudeTokens(input: 10, cacheWrite: 100, cacheRead: 1000, output: 40))
        #expect(tally.result().sessions["s1"]?.today.output == 40)
    }

    @Test func contextIsTheMainConversationsLastReply() {
        var tally = ClaudeUsageTally()
        tally.add(ClaudeUsageRecord.parse(Data(Self.line(id: "m2", at: "2026-12-29T11:00:00.000Z", read: 50_000).utf8))!)
        tally.add(ClaudeUsageRecord.parse(Data(Self.line(id: "m1", at: "2026-12-29T10:00:00.000Z", read: 90_000).utf8))!)
        tally.add(ClaudeUsageRecord.parse(Data(Self.line(id: "m3", at: "2026-12-29T11:30:00.000Z", read: 9000, sidechain: true).utf8))!)
        #expect(tally.result().sessions["s1"]?.context == 50_110)
        #expect(tally.result().sessions["s1"]?.window == 200_000)
    }

    @Test func theWindowIsEstimatedFromTheModelsLargestContext() {
        var tally = ClaudeUsageTally()
        tally.add(ClaudeUsageRecord.parse(Data(Self.line(id: "m1", session: "a", at: "2026-12-29T10:00:00.000Z", read: 300_000).utf8))!)
        tally.add(ClaudeUsageRecord.parse(Data(Self.line(id: "m2", session: "b", at: "2026-12-29T10:00:00.000Z", read: 50_000).utf8))!)
        tally.add(ClaudeUsageRecord.parse(Data(Self.line(id: "m3", session: "c", at: "2026-12-29T10:00:00.000Z", model: "claude-haiku-5-5").utf8))!)
        #expect(tally.result().sessions["b"]?.window == 1_000_000)
        #expect(tally.result().sessions["c"]?.window == 200_000)
    }

    @Test func readsOnlyTodayAndContinuesWhereItStopped() throws {
        let root = try Self.folder([
            "p/s1.jsonl": [
                Self.line(id: "old", at: "2026-12-28T23:59:59.000Z", output: 999),
                Self.line(id: "m1", at: "2026-12-29T00:00:01.000Z", output: 7),
            ],
            "p/s1/subagents/agent-1.jsonl": [Self.line(id: "sub", at: "2026-12-29T09:00:00.000Z", output: 1, sidechain: true)],
            "p/s1/subagents/workflows/w1/agent-2.jsonl": [Self.line(id: "deep", at: "2026-12-29T09:00:00.000Z", output: 2, sidechain: true)],
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let reader = ClaudeUsageReader(roots: [root])
        #expect(reader.read(now: Self.now, calendar: Self.utc).today.output == 10)
        #expect(reader.read(now: Self.now, calendar: Self.utc).today.output == 10)

        // A line that is still being written is left for the next read.
        let url = root.appendingPathComponent("p/s1.jsonl")
        let line = Self.line(id: "m2", at: "2026-12-29T11:00:00.000Z", output: 20)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.prefix(80).utf8))
        try FileManager.default.setAttributes([.modificationDate: Self.now], ofItemAtPath: url.path)
        #expect(reader.read(now: Self.now, calendar: Self.utc).today.output == 10)
        try handle.write(contentsOf: Data((line.dropFirst(80) + "\n").utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Self.now], ofItemAtPath: url.path)
        #expect(reader.read(now: Self.now, calendar: Self.utc).today.output == 30)

        // The next day starts at zero.
        #expect(reader.read(now: Self.now + 86_400, calendar: Self.utc).today == ClaudeTokens())
    }

    @Test func findsTodayAtTheEndOfALongTranscript() throws {
        let filler = #"{"type":"user","timestamp":"2026-12-20T10:00:00.000Z","message":{"content":""# + String(repeating: "x", count: 4000) + #""}}"#
        var lines = Array(repeating: filler, count: 1500)
        // An old time inside today's line must not be taken for the line's own.
        lines += (0..<400).map { index in
            #"{"toolUseResult":{"timestamp":"2020-01-01T00:00:00.000Z"},"pad":""# + String(repeating: "y", count: 4000) + "\","
                + Self.line(id: "m\(index)", at: "2026-12-29T08:00:00.000Z", output: 1).dropFirst()
        }
        let root = try Self.folder(["p/s1.jsonl": lines])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(ClaudeUsageReader(roots: [root]).read(now: Self.now, calendar: Self.utc).today.output == 400)
    }

    @Test func anOpenSessionFromYesterdayShowsItsContextButNoTokens() throws {
        let root = try Self.folder(
            ["p/s1.jsonl": [Self.line(id: "old", at: "2026-12-28T10:00:00.000Z")]],
            modified: Self.now - 86_400)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = ClaudeUsageReader(roots: [root]).read(open: ["s1"], now: Self.now, calendar: Self.utc)
        #expect(snapshot.today == ClaudeTokens())
        #expect(snapshot.sessions["s1"]?.context == 1110)
    }

    @Test func linkedConfigFoldersCountOnce() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = FileManager.default
        try manager.createDirectory(at: home.appendingPathComponent(".claude/projects"), withIntermediateDirectories: true)
        try manager.createDirectory(at: home.appendingPathComponent(".claude-work"), withIntermediateDirectories: true)
        try manager.createDirectory(at: home.appendingPathComponent(".claude-other/projects"), withIntermediateDirectories: true)
        try manager.createSymbolicLink(
            at: home.appendingPathComponent(".claude-work/projects"),
            withDestinationURL: home.appendingPathComponent(".claude/projects"))
        let folders = ClaudeUsageReader.projectFolders(
            home: home, environment: ["CLAUDE_CONFIG_DIR": home.appendingPathComponent(".claude-work").path])
        #expect(folders.count == 2)
    }

    @Test func formatsCounts() {
        #expect(ClaudeTokenFormat.short(940) == "940")
        #expect(ClaudeTokenFormat.short(12_440) == "12.4K")
        #expect(ClaudeTokenFormat.short(200_000) == "200K")
        #expect(ClaudeTokenFormat.short(999_960) == "1M")
        #expect(ClaudeTokenFormat.short(142_094_588) == "142M")
    }
}
