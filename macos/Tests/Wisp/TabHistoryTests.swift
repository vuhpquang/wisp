import Testing
import Foundation
@testable import Ghostty

@Suite
struct TabHistoryTests {
    private func procArgs(_ argv: [String], env: [String], exec: String = "/usr/local/bin/claude") -> [UInt8] {
        var argc = Int32(argv.count)
        var bytes = withUnsafeBytes(of: &argc) { Array($0) }
        bytes += Array(exec.utf8) + [0, 0, 0]
        for arg in argv + env { bytes += Array(arg.utf8) + [0] }
        return bytes + [0]
    }

    @Test func parsesArgumentsAndEnvironment() throws {
        let parsed = try #require(ProcArgs.parse(procArgs(
            ["claude", "--dangerously-skip-permissions"],
            env: ["CLAUDE_CONFIG_DIR=/Users/me/.claude-work", "TERM=xterm-ghostty", "EMPTY="])))
        #expect(parsed.arguments == ["claude", "--dangerously-skip-permissions"])
        #expect(parsed.environment["CLAUDE_CONFIG_DIR"] == "/Users/me/.claude-work")
        #expect(parsed.environment["TERM"] == "xterm-ghostty")
        #expect(parsed.environment["EMPTY"] == "")
    }

    @Test func recognizesClaude() {
        #expect(ClaudeSession.isClaude(["claude"]))
        #expect(ClaudeSession.isClaude(["/opt/homebrew/bin/claude", "-r"]))
        #expect(ClaudeSession.isClaude(["node", "/usr/lib/node_modules/@anthropic-ai/claude-code/cli.js"]))
        #expect(!ClaudeSession.isClaude(["zsh"]))
        #expect(!ClaudeSession.isClaude(["node", "server.js"]))
        #expect(!ClaudeSession.isClaude([]))
    }

    @Test func resumeCommandKeepsSafeFlagsOnly() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let info = ClaudeSession.Info(
            sessionId: "a325e1e2-6a38-49bf-abae-3cbe1ebc8a44",
            configDir: home + "/.claude-work",
            arguments: ["claude", "--dangerously-skip-permissions", "--model", "opus", "--resume", "old",
                        "--permission-mode=plan", "fix the bug; rm -rf /"])
        #expect(ClaudeSession.command(for: info) ==
            "CLAUDE_CONFIG_DIR=~/.claude-work claude --dangerously-skip-permissions --model opus "
            + "--permission-mode=plan --resume a325e1e2-6a38-49bf-abae-3cbe1ebc8a44")
    }

    @Test func resumeCommandWithoutConfigDir() {
        let info = ClaudeSession.Info(sessionId: "abc-123", configDir: nil, arguments: ["claude"])
        #expect(ClaudeSession.command(for: info) == "claude --resume abc-123")
    }

    @Test func quotesUnsafeValues() {
        #expect(ClaudeSession.shellQuoted("opus") == "opus")
        #expect(ClaudeSession.shellQuoted("~/.claude-work") == "~/.claude-work")
        #expect(ClaudeSession.shellQuoted("/My Dir") == "'/My Dir'")
        #expect(ClaudeSession.shellQuoted("it's") == "'it'\\''s'")
        #expect(ClaudeSession.shellQuoted("~user/$(x)") == "'~user/$(x)'")
        #expect(ClaudeSession.isSafeToken("a325e1e2-6a38"))
        #expect(!ClaudeSession.isSafeToken("x; rm"))
    }

    private func closed(_ title: String, at seconds: TimeInterval, _ reason: ClosedTab.Reason = .programExited) -> ClosedTab {
        ClosedTab(title: title, tab: .init(cwd: "~"), closedAt: Date(timeIntervalSince1970: seconds), reason: reason)
    }

    @Test func groupsTabsClosedTogether() {
        let tabs = [
            closed("a", at: 100), closed("b", at: 101), closed("c", at: 103),
            closed("d", at: 200, .closed),
            closed("e", at: 300), closed("f", at: 302, .closed),
        ]
        let batches = TabHistoryStore.batches(of: tabs, gap: 5).map { $0.map(\.title) }
        #expect(batches == [["f"], ["e"], ["d"], ["c", "b", "a"]])
    }

    @Test func keepsPinnedFlagAndShowsIt() throws {
        var tab = ClosedTab(title: "logs", directory: "~/x", tab: .init(cwd: "~/x"), closedAt: Date(), reason: .closed)
        #expect(TabRecentlyClosedMenu.title(tab) == "logs — ~/x")
        tab.isPinned = true
        let decoded = try JSONDecoder().decode(ClosedTab.self, from: JSONEncoder().encode(tab))
        #expect(decoded.isPinned == true)
        #expect(TabRecentlyClosedMenu.title(decoded) == "logs — ~/x · Pinned")
        // Entries saved before the flag existed still load.
        let old = #"{"id":"6F1C3C1E-2C1B-4B7E-9E59-2A1B2C3D4E5F","title":"t","tab":{},"closedAt":0,"reason":"closed","agentSessions":0}"#
        #expect(try JSONDecoder().decode(ClosedTab.self, from: Data(old.utf8)).isPinned == nil)
    }

    @Test func countsAgentPanes() {
        let pane = TabLayout.Pane(split: .init(direction: "right", panes: [
            .init(cwd: "~", run: "claude --resume x"),
            .init(split: .init(direction: "down", panes: [.init(cwd: "~"), .init(run: "claude --resume y")])),
        ]))
        #expect(pane.agentCount == 2)
    }

    private func defaultsWithSnapshot(savedAt: Date) throws -> (UserDefaults, String) {
        let suite = "wisp.tests.tabhistory.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let open = [ClosedTab(title: "claude", tab: .init(cwd: "~/x", run: "claude --resume s1"),
                              closedAt: .distantPast, reason: .closed, agentSessions: 1)]
        defaults.set(try JSONEncoder().encode(open), forKey: TabHistoryStore.snapshotKey)
        defaults.set(savedAt, forKey: TabHistoryStore.snapshotKey + "At")
        return (defaults, suite)
    }

    @Test func offersTabsOpenWhenWispDied() throws {
        let (defaults, suite) = try defaultsWithSnapshot(savedAt: Date())
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TabHistoryStore(defaults: defaults)
        store.start(previousRunEnded: .init(started: nil, version: "0.3.5", crash: nil))
        #expect(store.tabs.map(\.reason) == [.wispQuitUnexpectedly])
        #expect(store.tabs.first?.tab.run == "claude --resume s1")
        #expect(store.tabs.first?.agentSessions == 1)
    }

    @Test func forgetsOldSnapshots() throws {
        let (defaults, suite) = try defaultsWithSnapshot(savedAt: Date(timeIntervalSince1970: 1000))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TabHistoryStore(defaults: defaults)
        store.start(previousRunEnded: .init(started: nil, version: "0.3.5", crash: nil))
        #expect(store.tabs.isEmpty)
    }

    @Test func cleanRunDoesNotOfferSnapshot() throws {
        let suite = "wisp.tests.tabhistory.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let open = [ClosedTab(title: "t", tab: .init(cwd: "~"), closedAt: .distantPast, reason: .closed)]
        defaults.set(try JSONEncoder().encode(open), forKey: TabHistoryStore.snapshotKey)
        defaults.set(Date(), forKey: TabHistoryStore.snapshotKey + "At")

        let store = TabHistoryStore(defaults: defaults)
        store.start(previousRunEnded: nil)
        #expect(store.tabs.isEmpty)
    }
}
