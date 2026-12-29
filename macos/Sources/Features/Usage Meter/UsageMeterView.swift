import SwiftUI

/// Claude Code's token use, read while the Agent Monitor is open.
final class ClaudeUsageModel: ObservableObject {
    /// Nil until the first read is done.
    @Published private(set) var snapshot: ClaudeUsageSnapshot?

    /// The sessions shown now, so one that hasn't replied today still shows its context.
    var openSessions: () -> Set<String> = { [] }

    private static let interval: TimeInterval = 30
    private let queue = DispatchQueue(label: "com.wisp.claude-usage", qos: .utility)
    private lazy var reader = ClaudeUsageReader()
    private var timer: Timer?
    private var isReading = false

    func start() {
        guard timer == nil else { return }
        refresh()
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = 3
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func refresh() {
        guard !isReading else { return }
        isReading = true
        let open = openSessions()
        queue.async { [weak self] in
            guard let self else { return }
            let snapshot = self.reader.read(open: open)
            DispatchQueue.main.async {
                self.isReading = false
                if snapshot != self.snapshot { self.snapshot = snapshot }
            }
        }
    }
}

/// Today's totals for every Claude Code session on this Mac.
struct ClaudeTodayBar: View {
    @ObservedObject var usage: ClaudeUsageModel

    var body: some View {
        HStack(spacing: 14) {
            Text("Claude Code Today")
                .fontWeight(.semibold)
            Spacer(minLength: 0)
            if let today = usage.snapshot?.today {
                figure("Input", today.input + today.cacheWrite)
                figure("Cached", today.cacheRead)
                figure("Output", today.output)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .font(.system(size: 11))
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: 30)
    }

    private func figure(_ title: String, _ count: Int) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            Text(ClaudeTokenFormat.short(count)).monospacedDigit()
        }
        .fixedSize()
        .help("\(count.formatted()) tokens")
        .accessibilityElement(children: .combine)
    }
}

/// How full a session's context window is. The window's size isn't in the
/// transcript, so the share is marked as an estimate.
struct ClaudeContextMeter: View {
    let session: ClaudeUsageSnapshot.Session

    var body: some View {
        if let context = session.context, let fraction = session.fraction {
            HStack(spacing: 5) {
                Capsule()
                    .fill(Color.secondary.opacity(0.2))
                    .frame(width: 36, height: 4)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(fraction > 0.8 ? Color.orange : Color.accentColor)
                            .frame(width: max(4, 36 * fraction), height: 4)
                    }
                Text("≈\(Int((fraction * 100).rounded()))%")
                    .monospacedDigit()
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .fixedSize()
            .help("Context: \(context.formatted()) tokens of an estimated \(ClaudeTokenFormat.short(session.window)). Output today: \(session.today.output.formatted()).")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Context about \(Int((fraction * 100).rounded())) percent full, estimated")
        }
    }
}
