import AppKit
import SwiftUI

/// Window > Scheduled Runs: every schedule, to pause, run, change or delete.
final class ScheduledRunsWindowController: NSWindowController {
    static let shared = ScheduledRunsWindowController()

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 400),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = "Scheduled Runs"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 520, height: 280)
        window.center()
        window.setFrameAutosaveName("WispScheduledRunsWindow")
        super.init(window: window)
        window.contentView = NSHostingView(rootView: ScheduledRunsView(store: .shared))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc func show(_ sender: Any? = nil) {
        WispTelemetry.featureOpened("scheduled_runs")
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Window > Scheduled Runs, below Process Monitor.
    static func installMenuItem() {
        guard let menu = NSApp.mainMenu?.item(withTitle: "Window")?.submenu else { return }
        let item = NSMenuItem(title: "Scheduled Runs", action: #selector(show(_:)), keyEquivalent: "")
        item.target = shared
        item.setImageIfDesired(systemSymbolName: "calendar.badge.clock")
        let index = menu.indexOfItem(withTitle: "Process Monitor")
        menu.insertItem(item, at: index < 0 ? 0 : index + 1)
    }
}

// MARK: - List

struct ScheduledRunsView: View {
    @ObservedObject var store: ScheduleStore
    @State private var editing: WispSchedule?
    @State private var deleting: WispSchedule?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(store.schedules.isEmpty ? "No Scheduled Runs" : "\(store.schedules.count) Scheduled")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    editing = WispSchedule()
                } label: {
                    Label("New Schedule", systemImage: "plus")
                }
                .disabled(store.fileError != nil)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()

            if let error = store.fileError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            List(store.schedules) { schedule in
                ScheduleRow(
                    schedule: schedule,
                    isRunning: store.running.contains(schedule.id),
                    store: store,
                    onEdit: { editing = schedule },
                    onDelete: { deleting = schedule })
                    .listRowSeparator(.hidden)
            }
            .listStyle(.inset)
        }
        .frame(minWidth: 520, minHeight: 280)
        .sheet(item: $editing) { schedule in
            ScheduleEditor(
                schedule: schedule,
                isNew: !store.schedules.contains { $0.id == schedule.id },
                onSave: { store.save($0) })
        }
        .alert(
            "Delete “\(deleting?.name ?? "")”?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            presenting: deleting
        ) { schedule in
            Button("Delete", role: .destructive) { store.delete(schedule.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It won't run again. A run that is going keeps going in its tab.")
        }
    }
}

private struct ScheduleRow: View {
    let schedule: WispSchedule
    let isRunning: Bool
    let store: ScheduleStore
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { !schedule.isPaused },
                set: { store.setPaused(schedule.id, !$0) }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .help(schedule.isPaused ? "Resume" : "Pause")
                .accessibilityLabel("\(schedule.name) on")

            Image(systemName: schedule.kind == .prompt ? "sparkles" : "terminal")
                .foregroundStyle(.secondary)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(schedule.name)
                        .font(.system(size: 12, weight: .medium))
                    if schedule.skipsPermissions {
                        Image(systemName: "exclamationmark.shield.fill")
                            .foregroundStyle(.orange)
                            .help("Runs without asking for permission")
                            .accessibilityLabel("Runs without asking for permission")
                    }
                }
                Text("\(schedule.timingText()) · \(((schedule.expandedDirectory as NSString).abbreviatingWithTildeInPath as NSString).lastPathComponent)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .opacity(schedule.isPaused ? 0.5 : 1)

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                if schedule.isPaused {
                    Text("Paused")
                } else if let next = schedule.nextRun {
                    Text("Next: \(Self.when(next))")
                }
                lastRun
            }
            .font(.system(size: 10))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)

            HStack(spacing: 2) {
                button("play.fill", "Run Now") { store.runNow(schedule.id) }
                    .disabled(isRunning)
                button("macwindow", "Show Tab") { store.showTab(of: schedule.id) }
                    .disabled(store.tab(of: schedule.id) == nil)
                button("pencil", "Edit", action: onEdit)
                button("trash", "Delete", action: onDelete)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onEdit)
    }

    @ViewBuilder
    private var lastRun: some View {
        if isRunning {
            Label("Running", systemImage: "circle.dotted").foregroundStyle(Color.accentColor)
        } else if let last = schedule.lastRun {
            switch last.outcome {
            // Wisp quit while it ran, or its tab was closed.
            case .started: Text("Started \(Self.when(last.at))")
            case .finished where (last.exitCode ?? 0) == 0:
                Label("Done \(Self.when(last.at))", systemImage: "checkmark.circle")
            case .finished:
                Label("Failed (\(last.exitCode ?? 1)) \(Self.when(last.at))", systemImage: "xmark.circle").foregroundStyle(.red)
            case .skippedRunning: Text("Skipped \(Self.when(last.at)), still running")
            case .skippedMissed: Text("Missed \(Self.when(last.at))")
            case .failed: Label(last.note ?? "Couldn't start", systemImage: "xmark.circle").foregroundStyle(.red)
            }
        }
    }

    private func button(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(title)
        .accessibilityLabel(title)
    }

    /// "14:30" today, else "Wed 14:30", or a date when it's more than a week away.
    static func when(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return time }
        if abs(date.timeIntervalSinceNow) < 6 * 86400 { return date.formatted(.dateTime.weekday(.abbreviated)) + " " + time }
        return date.formatted(.dateTime.day().month(.abbreviated)) + " " + time
    }
}

// MARK: - Editor

struct ScheduleEditor: View {
    @State var schedule: WispSchedule
    let isNew: Bool
    let onSave: (WispSchedule) -> Void
    @Environment(\.dismiss) private var dismiss

    private static let intervals = [5, 10, 15, 30, 60, 120, 180, 240, 360, 720, 1440]

    private var canSave: Bool {
        schedule.commandLine != nil && schedule.next(after: Date()) != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $schedule.name, prompt: Text(suggestedName))
                    Picker("Run", selection: $schedule.kind) {
                        Text("Command").tag(WispSchedule.Kind.command)
                        Text("Claude Prompt").tag(WispSchedule.Kind.prompt)
                    }
                    .pickerStyle(.segmented)
                    if schedule.kind == .command {
                        shellField("Command", text: $schedule.text, prompt: "npm test")
                    } else {
                        TextField("Prompt", text: $schedule.text, axis: .vertical)
                            .lineLimit(3...8)
                            .multilineTextAlignment(.leading)
                        shellField("Claude command", text: $schedule.claudeCommand, prompt: WispSchedule.defaultClaudeCommand)
                    }
                    LabeledContent("Folder") {
                        HStack {
                            Text(schedule.directory)
                                .lineLimit(1)
                                .truncationMode(.head)
                            Button("Choose…", action: chooseFolder)
                        }
                    }
                }

                Section {
                    Picker("Repeat", selection: $schedule.timing.repeats) {
                        Text("On Days").tag(WispSchedule.Timing.Repeat.days)
                        Text("At an Interval").tag(WispSchedule.Timing.Repeat.interval)
                    }
                    if schedule.timing.repeats == .days {
                        DatePicker("Time", selection: time, displayedComponents: .hourAndMinute)
                        LabeledContent("Days") {
                            HStack(spacing: 4) {
                                ForEach(weekdayOrder, id: \.self) { day in
                                    Toggle(Calendar.current.shortWeekdaySymbols[day - 1], isOn: weekday(day))
                                        .toggleStyle(.button)
                                        .controlSize(.small)
                                }
                            }
                        }
                    } else {
                        Picker("Interval", selection: $schedule.timing.everyMinutes) {
                            ForEach(Self.intervals, id: \.self) { Text(WispSchedule.intervalText($0)).tag($0) }
                        }
                    }
                    Picker("If missed while asleep or closed", selection: $schedule.missed) {
                        Text("Skip").tag(WispSchedule.Missed.skip)
                        Text("Run Once When Back").tag(WispSchedule.Missed.runOnce)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(isNew ? "Add" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding(12)
        }
        .frame(width: 500, height: schedule.kind == .prompt ? 480 : 390)
    }

    /// A field for something typed into the shell: only its text is monospaced.
    private func shellField(_ title: String, text: Binding<String>, prompt: String) -> some View {
        LabeledContent(title) {
            TextField(title, text: text, prompt: Text(prompt))
                .labelsHidden()
                .font(.system(.body, design: .monospaced))
        }
    }

    /// The start of the command or prompt, used when no name is typed.
    private var suggestedName: String {
        let first = schedule.text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return first.isEmpty ? "Nightly tests" : String(first.prefix(40))
    }

    private func save() {
        schedule.name = schedule.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if schedule.name.isEmpty { schedule.name = suggestedName }
        onSave(schedule)
        dismiss()
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: schedule.expandedDirectory)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        schedule.directory = (url.path as NSString).abbreviatingWithTildeInPath
    }

    private var weekdayOrder: [Int] {
        (0..<7).map { (Calendar.current.firstWeekday - 1 + $0) % 7 + 1 }
    }

    private func weekday(_ day: Int) -> Binding<Bool> {
        Binding(
            get: { schedule.timing.weekdays.contains(day) },
            set: { isOn in
                if isOn { schedule.timing.weekdays.insert(day) } else { schedule.timing.weekdays.remove(day) }
            })
    }

    private var time: Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(bySettingHour: schedule.timing.hour, minute: schedule.timing.minute, second: 0, of: Date()) ?? Date()
            },
            set: {
                let parts = Calendar.current.dateComponents([.hour, .minute], from: $0)
                schedule.timing.hour = parts.hour ?? 9
                schedule.timing.minute = parts.minute ?? 0
            })
    }
}
