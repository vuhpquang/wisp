import Testing
import Foundation
@testable import Ghostty

@Suite
struct WispTelemetryTests {
    final class FakeTransport: WispTelemetryTransport {
        var statuses: [Int?] = []
        var bodies: [Data] = []
        func post(_ body: Data, to endpoint: URL, userAgent: String, timeout: TimeInterval,
                  completion: @escaping (Int?) -> Void) {
            bodies.append(body)
            completion(statuses.isEmpty ? 202 : statuses.removeFirst())
        }
    }

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "wisp.tests.telemetry.\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    private func makeTelemetry(_ defaults: UserDefaults, enabled: Bool = true,
                               transport: WispTelemetryTransport = FakeTransport()) -> WispTelemetry {
        let settings = WispTelemetrySettings(defaults: defaults)
        settings.isEnabled = enabled
        let file = WispTelemetryQueueFile(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("wisp-telemetry-\(UUID().uuidString).json"))
        return WispTelemetry(version: "0.4.0", build: "7", settings: settings, transport: transport,
                             defaults: defaults, queueFile: file, delivery: .send)
    }

    @Test func validatesNamesAndProps() {
        #expect(WispTelemetryValidation.isValidName("app_crashed"))
        #expect(!WispTelemetryValidation.isValidName("App"))
        #expect(!WispTelemetryValidation.isValidName("a"))
        #expect(WispTelemetryValidation.check(name: "Bad-Name", props: [:]) == nil)
        let props = WispTelemetryValidation.check(name: "x_y", props: [
            "ok": .string(String(repeating: "a", count: 300)),
            "bad key": .int(1),
            "nan": .double(.nan),
        ])
        #expect(props?.keys.sorted() == ["ok"])
        if case .string(let s) = props?["ok"] { #expect(s.count == 200) }
    }

    @Test func recordsLaunchAndUpdate() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("0.3.5", forKey: WispTelemetry.lastVersionKey)
        let telemetry = makeTelemetry(defaults)
        telemetry.recordLaunch()
        #expect(telemetry.queue.map(\.name) == ["app_launched", "app_updated"])
        #expect(telemetry.queue.last?.props == ["from": .string("0.3.5"), "to": .string("0.4.0")])
    }

    @Test func offRecordsNothing() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let telemetry = makeTelemetry(defaults, enabled: false)
        telemetry.track("app_launched")
        #expect(telemetry.queue.isEmpty)
    }

    @Test func crashProps() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let telemetry = makeTelemetry(defaults)
        let started = Date(timeIntervalSince1970: 0)
        telemetry.recordPreviousRunEnding(.init(
            started: started, version: "0.3.5",
            crash: .init(exception: "EXC_BAD_ACCESS", signal: "SIGSEGV", frame: "Surface.draw",
                         version: "0.3.5", date: started.addingTimeInterval(3600))))
        telemetry.recordPreviousRunEnding(.init(started: started, version: "0.3.4", crash: nil),
                                          now: started.addingTimeInterval(120))
        #expect(telemetry.queue.map(\.name) == ["app_crashed", "app_crashed"])
        #expect(telemetry.queue[0].props == [
            "kind": .string("crash"), "exception": .string("EXC_BAD_ACCESS"), "signal": .string("SIGSEGV"),
            "frame": .string("Surface.draw"), "crashedVersion": .string("0.3.5"), "uptimeMin": .int(60),
        ])
        #expect(telemetry.queue[1].props == [
            "kind": .string("unclean_exit"), "crashedVersion": .string("0.3.4"), "uptimeMin": .int(2),
        ])
    }

    @Test func payloadMatchesWireFormat() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let telemetry = makeTelemetry(defaults)
        let body = try telemetry.payload([WispTelemetryEvent(
            name: "feature_opened", at: Date(timeIntervalSince1970: 0), props: ["feature": .string("supernode")])])
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["source"] as? String == "wisp")
        let client = try #require(json["client"] as? [String: Any])
        #expect(client["version"] as? String == "0.4.0")
        #expect(client["os"] as? String == "macOS")
        let event = try #require((json["events"] as? [[String: Any]])?.first)
        #expect(event["at"] as? String == "1970-01-01T00:00:00.000Z")
        #expect((event["props"] as? [String: String]) == ["feature": "supernode"])
        #expect(event["id"] == nil)
    }

    @MainActor
    @Test func flushRemovesDeliveredAndBacksOffOnErrors() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = FakeTransport()
        transport.statuses = [500]
        let telemetry = makeTelemetry(defaults, transport: transport)
        telemetry.track("app_launched")
        telemetry.flush()
        // The completion hops to the main queue.
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(telemetry.queue.count == 1)
        #expect(telemetry.retryDelay == WispTelemetry.firstRetryDelay)
        #expect(transport.bodies.count == 1)
        #expect(WispTelemetry.isDone(202))
        #expect(WispTelemetry.isDone(400))
        #expect(!WispTelemetry.isDone(429))
        #expect(!WispTelemetry.isDone(503))
    }

    @Test func parsesCrashReport() throws {
        let header = #"{"app_name":"ghostty","app_version":"0.3.5","bundleID":"com.vuhpquang.wisp","name":"ghostty"}"#
        let body = """
        {"exception":{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV"},"faultingThread":1,
         "threads":[{"frames":[{"symbol":"main"}]},{"triggered":true,"frames":[{"imageOffset":4},{"symbol":"Surface.draw"},{"symbol":"x"}]}]}
        """
        let report = try #require(WispCrashReport.parse(header + "\n" + body, date: Date(timeIntervalSince1970: 5)))
        #expect(report.exception == "EXC_BAD_ACCESS")
        #expect(report.signal == "SIGSEGV")
        #expect(report.frame == "Surface.draw")
        #expect(report.version == "0.3.5")

        let ghostty = #"{"app_name":"ghostty","bundleID":"com.mitchellh.ghostty"}"#
        #expect(WispCrashReport.parse(ghostty + "\n{}", date: Date()) == nil)
        #expect(WispCrashReport.isWispReportName("ghostty-2026-12-21-202133.ips"))
        #expect(!WispCrashReport.isWispReportName("Google Chrome-2026.ips"))
    }

    @Test func runStateDetectsUncleanExit() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-reports-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let first = WispRunState(defaults: defaults)
        first.begin(version: "0.3.5", now: Date(timeIntervalSinceNow: -60), reportsFolder: folder)
        #expect(first.previousRunEnded == nil)
        first.end()

        let second = WispRunState(defaults: defaults)
        second.begin(version: "0.3.5", now: Date(timeIntervalSinceNow: -30), reportsFolder: folder)
        #expect(second.previousRunEnded == nil)
        // No end(): it crashed. A crash report appears.
        let ips = #"{"app_name":"ghostty","app_version":"0.3.5","bundleID":"com.vuhpquang.wisp"}"#
            + "\n" + #"{"exception":{"type":"EXC_CRASH","signal":"SIGABRT"}}"#
        try ips.write(to: folder.appendingPathComponent("ghostty-2026-12-21-202133.ips"), atomically: true, encoding: .utf8)

        let third = WispRunState(defaults: defaults)
        third.begin(version: "0.4.0", reportsFolder: folder)
        #expect(third.previousRunEnded?.version == "0.3.5")
        #expect(third.previousRunEnded?.crash?.signal == "SIGABRT")
    }
}
