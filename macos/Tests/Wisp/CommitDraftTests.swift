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

    /// Runs git for real: what it prints is what is checked and sent.
    private func stagedFindings(_ before: [String: String], config: [String] = [], _ change: (URL) throws -> Void) throws -> [String: [String]] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-draft-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func git(_ arguments: String...) {
            _ = SuperNodeGit.run(["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false"] + arguments, in: folder.path)
        }
        for (path, text) in before { try Data(text.utf8).write(to: folder.appendingPathComponent(path)) }
        git("init", "-q")
        if config.count == 2 { git("config", config[0], config[1]) }
        git("add", "-A")
        git("commit", "-q", "-m", "start")
        try change(folder)
        git("add", "-A")
        let files = SuperNodeGit.stagedPatch(in: folder.path)
        #expect(!files.isEmpty)
        let findings = SuperNodeSecretCheck.findings(in: files, stagedPaths: SuperNodeGit.stagedPaths(in: folder.path))
        return Dictionary(grouping: findings, by: \.path).mapValues { $0.map(\.kind) }
    }

    @Test func aRenamedPrivateFileIsStillPrivate() throws {
        let found = try stagedFindings([".env": "A=1\nB=2\nC=3\n"]) {
            try FileManager.default.moveItem(at: $0.appendingPathComponent(".env"), to: $0.appendingPathComponent("settings.txt"))
        }
        #expect(found["settings.txt"] == ["was .env, .env file"])
    }

    @Test func theLineAfterAHunkHeaderIsChecked() throws {
        let body = "API_" + "TOKEN=abcd1234efgh\n" + (1...9).map { "  v\($0): \($0)\n" }.joined()
        let found = try stagedFindings(["notes.md": body]) {
            try Data(body.replacingOccurrences(of: "v8: 8", with: "v8: 80").utf8).write(to: $0.appendingPathComponent("notes.md"))
        }
        #expect(found["notes.md"] == ["password or key"])
    }

    @Test func windowsLineEndsDontHideTheNextFile() throws {
        let found = try stagedFindings(["a.txt": "one\r\n"]) {
            try Data("one\r\ntwo\r\n".utf8).write(to: $0.appendingPathComponent("a.txt"))
            try Data("X=1\r\n".utf8).write(to: $0.appendingPathComponent("b.env"))
        }
        #expect(found == ["b.env": [".env file"]])
    }

    @Test func windowsLineEndsStayInAPatch() {
        let text = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1,2 @@\n one\r\n+two\r\n"
        let files = SuperNodePatchFile.parse(text)
        #expect(files[0].hunks[0].lines == [" one\r", "+two\r"])
        #expect(files[0].patch(for: files[0].hunks[0]) == text)
    }

    @Test func aPrivateNameMissingFromThePatchIsReported() {
        let findings = SuperNodeSecretCheck.findings(in: [patch("a.ts", ["+let a = 1"])], stagedPaths: ["a.ts", "odd\tname/.env"])
        #expect(findings.map(\.path) == ["odd\tname/.env"])
    }

    @Test func configValuesNeedNoQuotes() {
        let line = "+  db_" + "password: hunter2hunter2"
        #expect(!SuperNodeSecretCheck.findings(in: [patch("app.yml", [line])]).isEmpty)
        #expect(SuperNodeSecretCheck.findings(in: [patch("app.py", ["+password = read_password()"])]).isEmpty)
        #expect(SuperNodeSecretCheck.findings(in: [patch("app.yml", ["+password: ${DB_PASSWORD}", "+tokens: 12"])]).isEmpty)
    }

    /// Forms that 0.4.1 missed. The value is made up and joined here, so no scanner takes it for a leak.
    @Test(arguments: [
        ("settings.py", "SECRET_KEY = '%'"), ("config.ts", "  secretKey: \"%\","), ("main.go", "password := \"%\""),
        ("Config.swift", "static let apiKey: String = \"%\""), ("a.rb", "'password' => '%'"), ("a.js", "const token = `%`"),
        ("deploy.sh", "curl -H 'Authorization: Bearer %' x"), ("Dockerfile", "ENV DB_PASSWORD=%"), ("deploy.sh", "export db_password=%"),
        ("x.service", "Environment=API_TOKEN=%"), ("a.py", "client_secret_value = \"%\""), ("a.sh", "login --password %"),
        ("a.ts", "\"https://chat.example.com/messages?key=x&token=%\""), ("a.ts", "url = 'redis://:%@cache/0'"),
        (".dev.vars", "FOO=%"), (".env-prod", "FOO=%"), ("terraform.tfstate", "%"), ("my notes.yml", "db_password: %"),
    ])
    func commonFormsAreFlagged(path: String, line: String) {
        let value = "abcd1234" + "efgh5678" + "IJKL"
        #expect(!SuperNodeSecretCheck.findings(in: [patch(path, ["+" + line.replacingOccurrences(of: "%", with: value)])]).isEmpty)
    }

    /// Terraform, Go and hand-aligned config put a lot of space around "=".
    @Test(arguments: [1, 9, 40, 300], [" ", "\t"])
    func alignedValuesAreFlagged(count: Int, blank: String) {
        let value = "abcd1234" + "efgh5678", space = String(repeating: blank, count: count)
        for (path, line) in [
            ("main.tf", "password\(space)=\(space)\"\(value)\""), ("x.tfvars", "db_password\(space)=\(space)\(value)"),
            ("a.go", "\(space)Password:\(space)\"\(value)\","), ("a.yml", "\(space)api_key:\(space)\(value)"),
        ] {
            #expect(!SuperNodeSecretCheck.findings(in: [patch(path, ["+" + line])]).isEmpty, "\(path)")
        }
    }

    @Test func oddValuesAreFlagged() {
        let user = String(repeating: "u", count: 120)
        for line in ["+password = \"ab`cd1234" + "efgh\"", "+db = \"postgres://\(user):s3cret" + "pass@host/db\"", "+token = \"%abcd1234" + "efgh\""] {
            #expect(!SuperNodeSecretCheck.findings(in: [patch("a.js", [line])]).isEmpty, "\(line)")
        }
    }

    @Test(arguments: [
        ("a.ts", "tokenType: \"refresh\","), ("a.ts", "tokenUrl: \"https://example.com/oauth2/token\""),
        ("en.json", "\"password\": \"Enter your password\""), ("a.py", "connect(password=settings.password)"),
        ("a.md", "This is a basic internationalization guide"), ("a.swift", "let secretName = \"my-secret\""),
        ("ci.yml", "token: ${{ secrets.GITHUB_TOKEN }}"), ("a.swift", "let maxTokens = 1000000000"), ("a.sh", "export TOKEN=$(cat file)"),
    ])
    func harmlessNamesAreNotFlagged(path: String, line: String) {
        #expect(SuperNodeSecretCheck.findings(in: [patch(path, ["+" + line])]).isEmpty)
    }

    /// One pattern took time with the square of the length: 22 s for 40,000 characters.
    @Test func aVeryLongLineIsCheckedQuickly() {
        let long = "+" + String(repeating: "abc3", count: 50_000)
        let started = Date()
        let blank = Array(repeating: "+", count: 50_000)
        _ = SuperNodeSecretCheck.findings(in: [patch("a.yml", blank)])
        let findings = SuperNodeSecretCheck.findings(in: [patch("a.js", [long, "+password = \"abcd1234" + "efgh\""])])
        #expect(!findings.isEmpty)
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test func gitSettingsDontChangeTheNames() throws {
        let found = try stagedFindings(["a.txt": "one\n"], config: ["diff.noprefix", "true"]) {
            try Data("X=1\n".utf8).write(to: $0.appendingPathComponent("b.env"))
            try Data("two\n".utf8).write(to: $0.appendingPathComponent("a.txt"))
        }
        #expect(found == ["b.env": [".env file"]])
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
