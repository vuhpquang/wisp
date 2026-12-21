import AppKit
import Combine
import Foundation

/// Anonymous usage events to Pulse (`pulse.vuhpquang.com`), the owner's own analytics service: launches,
/// updates, crashes, tabs lost to exited programs and features opened. A copy of app-shell's
/// `TelemetryKit` (Wisp doesn't use app-shell so upstream merges stay clean), with the same wire format,
/// limits and queue behaviour:
///
/// - Events wait in `Application Support/<bundle id>/telemetry-queue.json` (≤ 1000, oldest dropped;
///   ≤ 500 per install per day) and are sent 10 s after launch, then hourly and at quit, ≤ 100 per request.
/// - 2xx removes a batch; a 4xx other than 429 drops it; network errors, 5xx and 429 back off 1 min → 6 h.
/// - "Share anonymous usage data" off (`WispTelemetrySettings`): nothing is queued, the queue is deleted.
/// - Nothing identifies a person: a random install UUID, app version, macOS version, Mac model, locale.
///   Never file names, paths, commands or terminal content.
/// - DEBUG builds send nothing unless `WISP_TELEMETRY_SEND=1`; `WISP_TELEMETRY_LOG=1` prints payloads.
final class WispTelemetry {
    static private(set) var shared: WispTelemetry?

    enum Delivery: Equatable { case send, log, discard }

    static let source = "wisp"
    static let endpoint = URL(string: "https://pulse.vuhpquang.com/e")!

    static let installIdKey = "WispTelemetryInstallId"
    static let lastVersionKey = "WispTelemetryLastVersion"
    static let dayKey = "WispTelemetryDay"
    static let dayCountKey = "WispTelemetryDayCount"

    static let maxQueue = 1000
    static let maxPerDay = 500
    static let batchSize = 100
    static let minFlushInterval: TimeInterval = 60
    static let firstFlushDelay: TimeInterval = 10
    static let flushInterval: TimeInterval = 3600
    static let firstRetryDelay: TimeInterval = 60
    static let maxRetryDelay: TimeInterval = 6 * 3600
    static let requestTimeout: TimeInterval = 20
    static let quitTimeout: TimeInterval = 2

    let version: String
    let build: String
    let settings: WispTelemetrySettings
    let transport: WispTelemetryTransport
    let defaults: UserDefaults
    let queueFile: WispTelemetryQueueFile
    let delivery: Delivery
    let now: () -> Date

    private(set) var queue: [WispTelemetryEvent]
    private(set) var retryDelay: TimeInterval = 0
    private(set) var nextAttempt: Date?
    private(set) var lastFlush: Date?
    private(set) var isFlushing = false

    private let io = DispatchQueue(label: "wisp.telemetry.io", qos: .utility)
    private var settingsSubscription: AnyCancellable?
    private var timer: Timer?
    private var retryWork: DispatchWorkItem?

    // MARK: Setup

    /// Sets `shared` and records `app_launched` (and `app_updated` after an update). Call once at launch.
    @discardableResult
    static func start() -> WispTelemetry {
        let info = Bundle.main.infoDictionary ?? [:]
        let telemetry = WispTelemetry(
            version: info["CFBundleShortVersionString"] as? String ?? "0.0.0",
            build: info["CFBundleVersion"] as? String ?? "0",
            settings: .shared,
            transport: URLSessionTelemetryTransport(),
            defaults: .ghostty,
            queueFile: .standard(folder: Bundle.main.bundleIdentifier ?? "com.vuhpquang.wisp"),
            delivery: deliveryFromEnvironment())
        shared = telemetry
        telemetry.recordLaunch()
        telemetry.startSchedule()
        return telemetry
    }

    /// Queue an event on the shared instance, if telemetry started.
    static func track(_ name: String, _ props: [String: WispTelemetryValue] = [:]) {
        shared?.track(name, props)
    }

    /// `feature_opened {feature}`. `feature` is a short, stable snake_case id, never user data.
    static func featureOpened(_ feature: String) {
        track("feature_opened", ["feature": .string(feature)])
    }

    static func deliveryFromEnvironment() -> Delivery {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["WISP_TELEMETRY_LOG"] == "1" { return .log }
        if env["WISP_TELEMETRY_SEND"] == "1" { return .send }
        return .discard
        #else
        return .send
        #endif
    }

    init(version: String, build: String, settings: WispTelemetrySettings, transport: WispTelemetryTransport,
         defaults: UserDefaults, queueFile: WispTelemetryQueueFile, delivery: Delivery,
         now: @escaping () -> Date = Date.init) {
        self.version = version
        self.build = build
        self.settings = settings
        self.transport = transport
        self.defaults = defaults
        self.queueFile = queueFile
        self.delivery = delivery
        self.now = now
        queue = settings.isEnabled ? queueFile.load() : []
        if !settings.isEnabled { queueFile.delete() }

        settingsSubscription = settings.$isEnabled
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in if !enabled { self?.dropEverything() } }
    }

    /// `app_launched`, and `app_updated {from, to}` when the version differs from the previous launch.
    func recordLaunch() {
        let last = defaults.string(forKey: Self.lastVersionKey)
        defaults.set(version, forKey: Self.lastVersionKey)
        track("app_launched")
        if let last, last != version {
            track("app_updated", ["from": .string(last), "to": .string(version)])
        }
    }

    private func startSchedule() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.firstFlushDelay) { [weak self] in self?.flush() }
        timer = Timer.scheduledTimer(withTimeInterval: Self.flushInterval, repeats: true) { [weak self] _ in
            self?.flush()
        }
    }

    private func dropEverything() {
        queue.removeAll()
        retryWork?.cancel()
        retryDelay = 0
        nextAttempt = nil
        persist()
    }

    // MARK: Recording

    /// Queues one event. Names match `^[a-z][a-z0-9_]{1,47}$`, prop keys `^[a-zA-Z][a-zA-Z0-9_]{0,31}$`;
    /// anything else is dropped. At most 16 props; strings are cut to 200 characters.
    func track(_ name: String, _ props: [String: WispTelemetryValue] = [:]) {
        guard settings.isEnabled else { return }
        guard let props = WispTelemetryValidation.check(name: name, props: props),
              delivery != .discard, takeDailySlot() else { return }
        if delivery == .log { print("[telemetry] queued \(name) \(props)") }
        queue.append(WispTelemetryEvent(name: name, at: now(), props: props))
        if queue.count > Self.maxQueue { queue.removeFirst(queue.count - Self.maxQueue) }
        persist()
    }

    /// ≤ 500 events per install per calendar day (local time).
    private func takeDailySlot() -> Bool {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: now())
        let day = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        var count = defaults.string(forKey: Self.dayKey) == day ? defaults.integer(forKey: Self.dayCountKey) : 0
        guard count < Self.maxPerDay else { return false }
        count += 1
        defaults.set(day, forKey: Self.dayKey)
        defaults.set(count, forKey: Self.dayCountKey)
        return true
    }

    /// A random UUID made on first use; never a hardware id.
    var installId: String {
        if let id = defaults.string(forKey: Self.installIdKey), UUID(uuidString: id) != nil { return id }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: Self.installIdKey)
        return id
    }

    /// Pulse drops bare "Name/1.0" agents as bots, so this one says what it is.
    var userAgent: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "Wisp/\(version) (Macintosh; macOS \(os.majorVersion).\(os.minorVersion); "
            + "\(WispTelemetryClient.architecture)) WispTelemetry/1"
    }

    private func persist() {
        let snapshot = queue
        let file = queueFile
        io.async { file.save(snapshot) }
    }

    /// Waits until every queued write reached the disk (tests).
    func waitForSaves() {
        io.sync {}
    }

    // MARK: Sending

    func payload(_ events: [WispTelemetryEvent]) throws -> Data {
        try WispTelemetryCoding.encoder().encode(WispTelemetryPayload(
            source: Self.source,
            client: .current(installId: installId, version: version, build: build),
            events: events))
    }

    /// Sends the queue now, unless it was sent less than 60 s ago or a retry is still backing off.
    func flush() {
        guard settings.isEnabled, delivery != .discard, !isFlushing, !queue.isEmpty else { return }
        let start = now()
        if let nextAttempt, start < nextAttempt { return }
        if let lastFlush, start.timeIntervalSince(lastFlush) < Self.minFlushInterval { return }
        lastFlush = start
        sendNextBatch()
    }

    private func sendNextBatch() {
        let batch = Array(queue.prefix(Self.batchSize))
        guard settings.isEnabled, !batch.isEmpty else { finishFlush(); return }
        guard let body = try? payload(batch) else { remove(batch); sendNextBatch(); return }
        if delivery == .log {
            print("[telemetry] POST \(Self.endpoint.absoluteString)\n\(String(decoding: body, as: UTF8.self))")
            remove(batch)
            sendNextBatch()
            return
        }

        isFlushing = true
        transport.post(body, to: Self.endpoint, userAgent: userAgent, timeout: Self.requestTimeout) { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let status, Self.isDone(status) else {
                    self.backOff()
                    self.finishFlush()
                    return
                }
                self.remove(batch)
                if (200..<300).contains(status) {
                    self.retryDelay = 0
                    self.nextAttempt = nil
                }
                self.sendNextBatch()
            }
        }
    }

    private func finishFlush() {
        isFlushing = false
        persist()
    }

    /// 2xx = delivered; 4xx except 429 = the server will never take it (dropped). Anything else retries.
    static func isDone(_ status: Int) -> Bool {
        (200..<300).contains(status) || ((400..<500).contains(status) && status != 429)
    }

    private func remove(_ batch: [WispTelemetryEvent]) {
        let ids = Set(batch.map(\.id))
        queue.removeAll { ids.contains($0.id) }
    }

    private func backOff() {
        retryDelay = retryDelay == 0 ? Self.firstRetryDelay : min(retryDelay * 2, Self.maxRetryDelay)
        nextAttempt = now().addingTimeInterval(retryDelay)
        retryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay + 1, execute: work)
    }

    /// Wisp is quitting: save the queue, then try one batch for at most 2 s.
    func applicationWillTerminate() {
        timer?.invalidate()
        retryWork?.cancel()
        io.sync { queueFile.save(queue) }
        guard settings.isEnabled, delivery == .send, !isFlushing, !queue.isEmpty else { return }
        if let nextAttempt, now() < nextAttempt { return }
        let batch = Array(queue.prefix(Self.batchSize))
        guard let body = try? payload(batch) else { return }

        let done = DispatchSemaphore(value: 0)
        var result: Int?
        transport.post(body, to: Self.endpoint, userAgent: userAgent, timeout: Self.quitTimeout) { status in
            result = status
            done.signal()
        }
        _ = done.wait(timeout: .now() + Self.quitTimeout)
        guard let result, Self.isDone(result) else { return }
        remove(batch)
        io.sync { queueFile.save(queue) }
    }
}

// MARK: - Settings

/// "Share anonymous usage data", on by default (owner decision, Pulse spec). Stored in Wisp's defaults.
final class WispTelemetrySettings: ObservableObject {
    static let shared = WispTelemetrySettings(defaults: .ghostty)
    static let enabledKey = "WispTelemetryEnabled"

    private let defaults: UserDefaults

    @Published var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Self.enabledKey) }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        isEnabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
    }
}

// MARK: - Wire format

/// One property value: a string, a whole number, a number or a flag (Pulse accepts nothing else).
enum WispTelemetryValue: Equatable, Codable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else { self = .string(try c.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case let .string(v): try c.encode(v)
        case let .int(v): try c.encode(v)
        case let .double(v): try c.encode(v)
        case let .bool(v): try c.encode(v)
        }
    }
}

/// An event waiting in the queue. `id` only lives in the queue file; it is never sent.
struct WispTelemetryEvent: Codable, Equatable {
    var id = UUID()
    var name: String
    var at: Date
    var props: [String: WispTelemetryValue]?

    init(name: String, at: Date, props: [String: WispTelemetryValue]? = nil) {
        self.name = name
        self.at = at
        self.props = props?.isEmpty == true ? nil : props
    }
}

/// Facts about the install sent with every batch (Pulse spec "Wire format" → `client`).
struct WispTelemetryClient: Codable, Equatable {
    var id: String
    var version: String
    var build: String
    var os: String
    var osVersion: String
    var model: String
    var arch: String
    var locale: String
    var tz: String
    var screen: String?

    static func current(installId: String, version: String, build: String) -> WispTelemetryClient {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var osVersion = "\(os.majorVersion).\(os.minorVersion)"
        if os.patchVersion != 0 { osVersion += ".\(os.patchVersion)" }
        let screen = NSScreen.main.map { "\(Int($0.frame.width))x\(Int($0.frame.height))" }
        return .init(id: installId, version: version, build: build, os: "macOS", osVersion: osVersion,
                     model: hardwareModel(), arch: architecture, locale: Locale.current.identifier,
                     tz: TimeZone.current.identifier, screen: screen)
    }

    /// `hw.model`, e.g. "Mac16,1".
    static func hardwareModel() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return "unknown" }
        return String(cString: buffer)
    }

    static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }
}

/// `POST /e` body: `{source, client, events: [{name, at, props}]}`.
struct WispTelemetryPayload: Encodable {
    struct Event: Encodable {
        var name: String
        var at: Date
        var props: [String: WispTelemetryValue]?
    }

    var source: String
    var client: WispTelemetryClient
    var events: [Event]

    init(source: String, client: WispTelemetryClient, events: [WispTelemetryEvent]) {
        self.source = source
        self.client = client
        self.events = events.map { Event(name: $0.name, at: $0.at, props: $0.props) }
    }
}

enum WispTelemetryCoding {
    /// ISO 8601 in UTC with milliseconds: `2026-12-20T06:00:00.000Z`.
    static func string(from date: Date) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }

    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(string(from: date))
        }
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            guard let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(s) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not an ISO 8601 date: \(s)")
            }
            return date
        }
        return d
    }
}

/// The Pulse wire rules, checked before an event is queued so bad data never reaches the server.
enum WispTelemetryValidation {
    static let maxProps = 16
    static let maxString = 200

    /// `^[a-z][a-z0-9_]{1,47}$`
    static func isValidName(_ name: String) -> Bool {
        name.range(of: "^[a-z][a-z0-9_]{1,47}$", options: .regularExpression) != nil
    }

    /// `^[a-zA-Z][a-zA-Z0-9_]{0,31}$`
    static func isValidKey(_ key: String) -> Bool {
        key.range(of: "^[a-zA-Z][a-zA-Z0-9_]{0,31}$", options: .regularExpression) != nil
    }

    /// The props to send, or nil when the event must be dropped (bad name). Bad keys and non-finite
    /// numbers are dropped, keys beyond 16 (by sorted key) too; strings are cut to 200 characters.
    static func check(name: String, props: [String: WispTelemetryValue]) -> [String: WispTelemetryValue]? {
        guard isValidName(name) else { return nil }
        var kept: [String: WispTelemetryValue] = [:]
        for key in props.keys.sorted() where isValidKey(key) {
            guard kept.count < maxProps else { break }
            switch props[key]! {
            case let .string(s): kept[key] = .string(String(s.prefix(maxString)))
            case let .double(d) where !d.isFinite: continue
            case let value: kept[key] = value
            }
        }
        return kept
    }
}

// MARK: - Queue file and transport

/// The queue on disk: a JSON array of events. A missing or damaged file loads as empty.
struct WispTelemetryQueueFile {
    let url: URL

    /// `~/Library/Application Support/<folder>/telemetry-queue.json`.
    static func standard(folder: String) -> WispTelemetryQueueFile {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return .init(url: base.appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent("telemetry-queue.json"))
    }

    func load() -> [WispTelemetryEvent] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? WispTelemetryCoding.decoder().decode([WispTelemetryEvent].self, from: data)) ?? []
    }

    func save(_ events: [WispTelemetryEvent]) {
        if events.isEmpty { delete(); return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? WispTelemetryCoding.encoder().encode(events).write(to: url, options: .atomic)
    }

    func delete() {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Network seam of `WispTelemetry` (a fake in tests). Calls back with the HTTP status, nil on errors.
protocol WispTelemetryTransport {
    func post(_ body: Data, to endpoint: URL, userAgent: String, timeout: TimeInterval,
              completion: @escaping (Int?) -> Void)
}

struct URLSessionTelemetryTransport: WispTelemetryTransport {
    func post(_ body: Data, to endpoint: URL, userAgent: String, timeout: TimeInterval,
              completion: @escaping (Int?) -> Void) {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = timeout
        request.httpShouldHandleCookies = false
        URLSession.shared.dataTask(with: request) { _, response, _ in
            completion((response as? HTTPURLResponse)?.statusCode)
        }.resume()
    }
}
