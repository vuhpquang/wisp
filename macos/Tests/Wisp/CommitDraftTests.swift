import AppKit
import Testing
@testable import Ghostty

@Suite
struct CommitDraftTests {
    private func patch(_ path: String, _ lines: [String]) -> SuperNodePatchFile {
        SuperNodePatchFile.parse("""
        diff --git a/\(path) b/\(path)
        index 111..222 100644
        --- a/\(path)
        +++ b/\(path)
        @@ -1,\(lines.count) +1,\(lines.count) @@
        \(lines.joined(separator: "\n"))
        """)[0]
    }

    @Test func flagsPrivateFiles() {
        for path in [".env", "app/.env.local", "prod.env", "certs/server.pem", "id_ed25519", "config/credentials.json", ".npmrc"] {
            #expect(SuperNodeSecretCheck.privateFile(path) != nil, "\(path)")
        }
        for path in [".env.example", "src/environment.ts", "README.md", "keyboard.swift"] {
            #expect(SuperNodeSecretCheck.privateFile(path) == nil, "\(path)")
        }
    }

    /// Made-up values, put together here so no scanner takes this file for a leak.
    @Test func flagsSecretsInAddedRemovedAndUnchangedLines() {
        let token = "gh" + "p_" + String(repeating: "a1B2", count: 9)
        let samples = [
            "+let token = \"\(token)\"",
            "-AWS = " + "AKIA" + "ABCDEFGHIJKLMNOP",
            " -----BEGIN RSA " + "PRIVATE KEY-----",
            "+  \"apiKey\": \"" + "abcd1234efgh\"",
            "+export DB_" + "PASSWORD=hunter2hunter2",
            "+url = postgres://me:" + "s3cretpass@db.example.com/app",
            "+key: sk-" + "ant-api03-abcdefghijklmnop",
        ]
        for sample in samples {
            #expect(!SuperNodeSecretCheck.findings(in: [patch("src/a.txt", [sample])]).isEmpty, "\(sample)")
        }
    }

    @Test func ordinaryCodeIsNotFlagged() {
        let lines = [
            "+let token = tokenizer.next()",
            "+password = \"${DB_PASSWORD}\"",
            "+API_TOKEN=$SECRET_FROM_VAULT",
            "+const apiKey = process.env.API_KEY",
            "+// See https://example.com:8080/docs for tokens",
        ]
        #expect(SuperNodeSecretCheck.findings(in: [patch("src/a.ts", lines)]).isEmpty)
    }

    @Test func aFindingNeverHoldsTheValue() {
        let value = "abcd1234efgh5678"
        let findings = SuperNodeSecretCheck.findings(in: [patch("a.ts", ["+secret = \"\(value)\""])])
        #expect(!findings.isEmpty)
        #expect(!String(describing: findings).contains(value))
    }

    @MainActor @Test func sendingSecretsIsNeverTheDefaultButton() {
        let finding = SuperNodeSecretCheck.Finding(path: ".env", kind: ".env file")
        for canLeaveOut in [true, false] {
            let alert = SuperNodeDiffView.secretAlert([finding], canLeaveOut: canLeaveOut)
            let defaults = alert.buttons.filter { $0.keyEquivalent == "\r" }.map(\.title)
            #expect(defaults == [canLeaveOut ? "Leave Out These Files" : "Cancel"])
        }
    }

    @Test func thePromptListsEveryFileAndCutsLargeOnes() {
        let small = patch("small.swift", ["+let a = 1"])
        let large = patch("large.txt", Array(repeating: "+" + String(repeating: "x", count: 99), count: 200))
        let text = SuperNodeCommitPrompt.text(files: [small, large], recentSubjects: ["feat: one"], limit: 2000)
        #expect(text.contains("feat: one"))
        #expect(text.contains("small.swift +1 -0"))
        #expect(text.contains("large.txt +200 -0"))
        #expect(text.contains("+let a = 1"))
        #expect(text.contains("[diff cut here]"))
        #expect(text.count < 2500)
    }

    @Test func smallPatchesAreKeptWhole() {
        #expect(SuperNodeCommitPrompt.fit(["abc", "def"], limit: 6) == ["abc", "def"])
        let cut = SuperNodeCommitPrompt.fit(["ab", String(repeating: "x", count: 50)], limit: 12)
        #expect(cut[0] == "ab")
        #expect(cut[1].hasPrefix("xxxxxxxxxx\n"))
    }

    @Test func tidiesTheReply() {
        #expect(SuperNodeCommitPrompt.clean("```\nfix: a\n\nbody\n```\n") == "fix: a\n\nbody")
        #expect(SuperNodeCommitPrompt.clean("\"fix: a\"") == "fix: a")
        #expect(SuperNodeCommitPrompt.clean("fix: use `x`") == "fix: use `x`")
    }

    @Test func claudeGetsNoToolsAndNoWayAroundPermissions() {
        let arguments = SuperNodeCommitDrafter.arguments
        let tools = arguments.firstIndex(of: "--tools")
        #expect(tools.map { arguments[$0 + 1] } == "")
        #expect(!arguments.contains { $0.contains("permission") })
    }
}
