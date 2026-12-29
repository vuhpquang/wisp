import SwiftUI

/// Settings > Agents: keeping the Mac awake, and the way to the schedules.
struct WispAgentSettings: View {
    @ObservedObject private var keepAwake = KeepAwake.shared
    @ObservedObject private var store = ScheduleStore.shared

    var body: some View {
        Form {
            Picker("Keep the Mac awake", selection: $keepAwake.mode) {
                ForEach(KeepAwakeMode.allCases) { Text($0.title).tag($0) }
            }
            LabeledContent("Scheduled runs") {
                HStack {
                    Text(store.schedules.isEmpty ? "None" : "\(store.schedules.filter { !$0.isPaused }.count) on")
                    Button("Open…") { ScheduledRunsWindowController.shared.show() }
                }
            }
        }
        .formStyle(.grouped)
    }
}
