import SwiftUI

/// Settings → Privacy: the "Share anonymous usage data" switch (Pulse), on by default.
struct WispPrivacySettings: View {
    @ObservedObject private var settings = WispTelemetrySettings.shared

    var body: some View {
        Form {
            Section {
                Toggle("Share anonymous usage data", isOn: $settings.isEnabled)
            } footer: {
                Text("""
                    Wisp sends launches, updates, crashes, tabs that closed because their programs were \
                    killed, and which Wisp features you open to pulse.vuhpquang.com, the developer's own \
                    analytics service, with a random install ID, the Wisp and macOS versions and the Mac \
                    model. Never commands, folders, file names or anything shown in a terminal. The \
                    server estimates the city from your IP address and does not store the address.
                    """)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }
}
