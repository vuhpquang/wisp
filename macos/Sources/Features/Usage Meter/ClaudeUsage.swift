import Foundation

/// Tokens of one or more Claude Code replies.
struct ClaudeTokens: Equatable {
    var input = 0
    var cacheWrite = 0
    var cacheRead = 0
    var output = 0

    /// Everything Claude read for a reply: how full its context window was.
    var context: Int { input + cacheWrite + cacheRead }

    static func + (lhs: ClaudeTokens, rhs: ClaudeTokens) -> ClaudeTokens {
        ClaudeTokens(
            input: lhs.input + rhs.input,
            cacheWrite: lhs.cacheWrite + rhs.cacheWrite,
            cacheRead: lhs.cacheRead + rhs.cacheRead,
            output: lhs.output + rhs.output)
    }

    static func += (lhs: inout ClaudeTokens, rhs: ClaudeTokens) {
        lhs = lhs + rhs
    }
}

/// One reply in a Claude Code transcript. A reply is written as several lines
/// that repeat its usage, so replies are counted by `id`.
struct ClaudeUsageRecord: Equatable {
    let id: String
    let sessionID: String
    let model: String?
    /// ISO 8601 in UTC, as written, which sorts by time as text.
    let timestamp: String
    let isSidechain: Bool
    let tokens: ClaudeTokens

    private static let marker = Array(#""usage":{"#.utf8)

    /// Most of a transcript is prompts and tool results; this finds the lines
    /// worth parsing as JSON quickly.
    static func mayHaveUsage(_ line: UnsafeRawBufferPointer) -> Bool {
        guard let base = line.baseAddress else { return false }
        return memmem(base, line.count, marker, marker.count) != nil
    }

    /// Parses one line of a transcript; nil for lines that aren't a reply with usage.
    static func parse(_ line: Data) -> ClaudeUsageRecord? {
        guard line.withUnsafeBytes(mayHaveUsage),
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              object["type"] as? String == "assistant",
              let timestamp = object["timestamp"] as? String,
              let session = object["sessionId"] as? String,
              let message = object["message"] as? [String: Any],
              let id = message["id"] as? String,
              let usage = message["usage"] as? [String: Any] else { return nil }
        func count(_ key: String) -> Int { usage[key] as? Int ?? 0 }
        return ClaudeUsageRecord(
            id: id,
            sessionID: session,
            model: message["model"] as? String,
            timestamp: timestamp,
            isSidechain: object["isSidechain"] as? Bool ?? false,
            tokens: ClaudeTokens(
                input: count("input_tokens"),
                cacheWrite: count("cache_creation_input_tokens"),
                cacheRead: count("cache_read_input_tokens"),
                output: count("output_tokens")))
    }
}

/// What the meter shows.
struct ClaudeUsageSnapshot: Equatable {
    struct Session: Equatable {
        /// Tokens of this session's replies today.
        var today = ClaudeTokens()
        /// Tokens in the context window after the last reply.
        var context: Int?
        var model: String?
        /// The size of the context window. Transcripts don't record it, so this is an estimate.
        var window: Int = 200_000
        fileprivate var contextAt = ""

        var fraction: Double? {
            context.map { min(1, Double($0) / Double(max(window, 1))) }
        }
    }

    var today = ClaudeTokens()
    var sessions: [String: Session] = [:]
}

/// Adds up replies, counting each one once.
struct ClaudeUsageTally {
    private var tokens: [String: ClaudeTokens] = [:]
    /// The most tokens any reply of a model had in its context, by model.
    private var largest: [String: Int] = [:]
    private(set) var snapshot = ClaudeUsageSnapshot()

    /// `countsToday` is false for replies read only to learn a session's context.
    mutating func add(_ record: ClaudeUsageRecord, countsToday: Bool = true) {
        if countsToday {
            let before = tokens[record.id] ?? ClaudeTokens()
            // Later lines of a reply can report more output than the first.
            let now = ClaudeTokens(
                input: max(before.input, record.tokens.input),
                cacheWrite: max(before.cacheWrite, record.tokens.cacheWrite),
                cacheRead: max(before.cacheRead, record.tokens.cacheRead),
                output: max(before.output, record.tokens.output))
            if now != before {
                tokens[record.id] = now
                let added = ClaudeTokens(
                    input: now.input - before.input,
                    cacheWrite: now.cacheWrite - before.cacheWrite,
                    cacheRead: now.cacheRead - before.cacheRead,
                    output: now.output - before.output)
                snapshot.today += added
                snapshot.sessions[record.sessionID, default: .init()].today += added
            }
        }

        // Subagents have a context of their own; the meter shows the main conversation's.
        guard record.tokens.context > 0 else { return }
        if let model = record.model { largest[model] = max(largest[model] ?? 0, record.tokens.context) }
        guard !record.isSidechain else { return }
        var session = snapshot.sessions[record.sessionID] ?? .init()
        if record.timestamp >= session.contextAt {
            session.context = record.tokens.context
            session.model = record.model
            session.contextAt = record.timestamp
            snapshot.sessions[record.sessionID] = session
        }
    }

    /// The totals, with each session's window size estimated from the largest
    /// context its model has had: a model seen above 200k has the 1M window.
    func result() -> ClaudeUsageSnapshot {
        var result = snapshot
        for (id, session) in result.sessions {
            guard let context = session.context else { continue }
            let seen = max(context, session.model.flatMap { largest[$0] } ?? 0)
            result.sessions[id]?.window = SuperNodeContext.contextWindow(model: session.model, tokens: seen)
        }
        return result
    }
}

/// Reads today's replies from Claude Code's transcripts on this Mac
/// (`<config folder>/projects/**/*.jsonl`). Nothing else is opened and nothing
/// is sent anywhere. Each read continues where the last one ended. Not thread
/// safe: use one reader from one queue.
final class ClaudeUsageReader {
    private let roots: [URL]
    private var dayStart = Date.distantPast
    private var tally = ClaudeUsageTally()
    private var offsets: [String: UInt64] = [:]
    /// Open sessions whose last reply was before today, already looked up.
    private var lookedUp: Set<String> = []

    init(roots: [URL] = ClaudeUsageReader.projectFolders()) {
        self.roots = roots
    }

    /// The projects folder of every Claude Code config folder: `~/.claude`,
    /// `$CLAUDE_CONFIG_DIR` and `~/.claude-*`. Folders that link to the same
    /// place count once.
    static func projectFolders(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        var folders = [home.appendingPathComponent(".claude")]
        if let dir = environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            folders.append(URL(fileURLWithPath: (dir as NSString).expandingTildeInPath))
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        folders += names.filter { $0.hasPrefix(".claude-") }.sorted().map { home.appendingPathComponent($0) }

        var seen: Set<String> = []
        return folders.map { $0.appendingPathComponent("projects").resolvingSymlinksInPath() }.filter { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                && isDirectory.boolValue && seen.insert(url.path).inserted
        }
    }

    /// Reads what's new. `open` names the sessions shown now, whose context is
    /// looked up even when they haven't replied today.
    func read(open: Set<String> = [], now: Date = Date(), calendar: Calendar = .current) -> ClaudeUsageSnapshot {
        let start = calendar.startOfDay(for: now)
        if start != dayStart {
            dayStart = start
            tally = ClaudeUsageTally()
            offsets = [:]
            lookedUp = []
        }
        let since = Self.timestamp(start)

        var older: [String: URL] = [:]
        for file in transcripts() {
            if file.modified >= start {
                readNew(file.url, size: file.size, since: since)
            } else {
                let id = file.url.deletingPathExtension().lastPathComponent
                if open.contains(id), !lookedUp.contains(id) { older[id] = file.url }
            }
        }
        for (id, url) in older {
            lookedUp.insert(id)
            readLastContext(url)
        }
        return tally.result()
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private struct File {
        let url: URL
        let modified: Date
        let size: UInt64
    }

    /// Every transcript: `<project>/<session>.jsonl`, and those of a session's
    /// subagents under `<project>/<session>/subagents/`. Plain file calls, since
    /// there are thousands of files and this runs again and again.
    private func transcripts() -> [File] {
        let manager = FileManager.default
        var files: [File] = []
        func add(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return }
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            files.append(File(url: URL(fileURLWithPath: path, isDirectory: false), modified: modified, size: UInt64(info.st_size)))
        }
        for root in roots {
            for project in (try? manager.contentsOfDirectory(atPath: root.path)) ?? [] {
                let folder = root.path + "/" + project
                for name in (try? manager.contentsOfDirectory(atPath: folder)) ?? [] {
                    if name.hasSuffix(".jsonl") {
                        add(folder + "/" + name)
                    } else if !name.contains(".") {
                        let subagents = folder + "/" + name + "/subagents"
                        for agent in (try? manager.contentsOfDirectory(atPath: subagents)) ?? [] {
                            let path = subagents + "/" + agent
                            if agent.hasSuffix(".jsonl") {
                                add(path)
                            } else if !agent.contains(".") {
                                // Those of a workflow are a few folders down.
                                for deeper in manager.subpaths(atPath: path) ?? [] where deeper.hasSuffix(".jsonl") {
                                    add(path + "/" + deeper)
                                }
                            }
                        }
                    }
                }
            }
        }
        return files
    }

    private static let chunk = 4 * 1024 * 1024
    private static let newline: UInt8 = 10

    private func readNew(_ url: URL, size: UInt64, since: String) {
        let known = offsets[url.path]
        // Nothing new, unless the file was replaced by a shorter one.
        if let known, known == size { return }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }

        var offset = known ?? 0
        if known == nil || offset > size { offset = Self.firstOffset(of: since, in: handle, size: size) }
        try? handle.seek(toOffset: offset)

        var rest = Data()
        while true {
            // The pool keeps memory flat: transcripts can be 100 MB and more.
            let more = autoreleasepool { () -> Bool in
                guard let data = try? handle.read(upToCount: Self.chunk), !data.isEmpty else { return false }
                rest.append(data)
                let used = rest.withUnsafeBytes { eachLine(of: $0, since: since) }
                offset += UInt64(used)
                rest = Data(rest.dropFirst(used))
                return true
            }
            if !more { break }
        }
        // A line still being written is read next time.
        offsets[url.path] = offset
    }

    /// Adds the replies in the complete lines of `bytes`; returns the length of those lines.
    private func eachLine(of bytes: UnsafeRawBufferPointer, since: String) -> Int {
        guard let base = bytes.baseAddress else { return 0 }
        var start = 0
        while start < bytes.count, let found = memchr(base + start, Int32(Self.newline), bytes.count - start) {
            let end = UnsafeRawPointer(found) - base
            let line = UnsafeRawBufferPointer(rebasing: bytes[start..<end])
            if ClaudeUsageRecord.mayHaveUsage(line),
               let record = ClaudeUsageRecord.parse(Data(line)), record.timestamp >= since {
                tally.add(record)
            }
            start = end + 1
        }
        return start
    }

    /// Where today starts in a transcript: a long session's file is mostly older
    /// days, so look back from the end in growing steps instead of reading it all.
    private static func firstOffset(of since: String, in handle: FileHandle, size: UInt64) -> UInt64 {
        var step: UInt64 = 1024 * 1024
        while step < size {
            let offset = size - step
            try? handle.seek(toOffset: offset)
            if let data = try? handle.read(upToCount: 1024 * 1024),
               let first = data.firstIndex(of: newline) {
                // The first complete line that has a time of its own.
                var start = data.index(after: first)
                while let end = data[start...].firstIndex(of: newline) {
                    if let object = (try? JSONSerialization.jsonObject(with: data[start..<end])) as? [String: Any],
                       let time = object["timestamp"] as? String {
                        if time < since { return offset + UInt64(start - data.startIndex) }
                        break
                    }
                    start = data.index(after: end)
                }
            }
            step *= 2
        }
        return 0
    }

    /// The context of a session that hasn't replied today, from the end of its transcript.
    private func readLastContext(_ url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 768 * 1024
        try? handle.seek(toOffset: size > window ? size - window : 0)
        guard let data = try? handle.readToEnd() else { return }
        for line in data.split(separator: Self.newline).reversed() {
            guard let record = ClaudeUsageRecord.parse(Data(line)), !record.isSidechain, record.tokens.context > 0 else { continue }
            tally.add(record, countsToday: false)
            return
        }
    }
}

/// Token counts as people read them: 940, 12.4K, 1.2M.
enum ClaudeTokenFormat {
    static func short(_ count: Int) -> String {
        switch count {
        case ..<1000: return "\(count)"
        case ..<999_950: return scaled(Double(count) / 1000, "K")
        case ..<999_950_000: return scaled(Double(count) / 1_000_000, "M")
        default: return scaled(Double(count) / 1_000_000_000, "B")
        }
    }

    private static func scaled(_ value: Double, _ unit: String) -> String {
        let text = String(format: value < 99.95 ? "%.1f" : "%.0f", value)
        return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + unit
    }
}
