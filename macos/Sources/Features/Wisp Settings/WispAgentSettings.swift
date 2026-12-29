import SwiftUI

/// Settings > Agents: keeping the Mac awake.
struct WispAgentSettings: View {
    @ObservedObject private var keepAwake = KeepAwake.shared

    var body: some View {
        Form {
            Picker("Keep the Mac awake", selection: $keepAwake.mode) {
                ForEach(KeepAwakeMode.allCases) { Text($0.title).tag($0) }
            }
        }
        .formStyle(.grouped)
    }
}
