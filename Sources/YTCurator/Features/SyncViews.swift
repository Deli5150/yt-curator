import SwiftUI

/// Google Sync section of the Settings window.
struct SyncSettingsSection: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let sync = app.sync
        Section {
            switch sync.phase {
            case .unavailable:
                LabeledContent("Status", value: "Not set up in this build")
            case .off:
                LabeledContent("Status", value: "Off")
                Button("Turn On Google Sync…") { Task { await app.turnOnSync() } }
                    .disabled(app.loginState != .signedIn)
            case .connecting:
                LabeledContent("Status") { ProgressView().controlSize(.small) }
            case .needsReconnect:
                LabeledContent("Status", value: "Needs reconnecting")
                Button("Reconnect…") { Task { await app.turnOnSync() } }
                    .disabled(app.loginState != .signedIn)
            case .idle, .syncing, .failed:
                if let account = sync.account { LabeledContent("Account", value: account) }
                LabeledContent("Last synced") {
                    if sync.phase == .syncing {
                        ProgressView().controlSize(.small)
                    } else if let last = sync.lastSynced {
                        Text(last, format: .relative(presentation: .named))
                    } else {
                        Text("Never")
                    }
                }
                if case .failed(let message) = sync.phase {
                    Text(message).font(.caption).foregroundStyle(.red)
                }
                Button("Sync Now") { sync.syncNow() }
                    .disabled(sync.phase == .syncing)
                Button("Turn Off Google Sync", role: .destructive) { Task { await sync.disconnect() } }
            }
        } header: {
            Text("Google Sync")
        } footer: {
            Text(footer(sync.phase))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func footer(_ phase: SyncEngine.Phase) -> String {
        if phase == .unavailable {
            return "Add a Google OAuth client (google-oauth.json) to enable syncing."
        }
        return "Syncs channels, loadouts, the selected playlist and completed videos across your Macs, "
            + "in a hidden app folder in the Google Drive of the account you sign in with. Unsynced playlist edits stay on this Mac."
    }
}

/// Sidebar footer button: Google Sync status at a glance; click to sync or turn it on.
struct SyncStatusButton: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let sync = app.sync
        if sync.isAvailable {
            Button {
                switch sync.phase {
                case .off, .needsReconnect: Task { await app.turnOnSync() }
                case .idle, .failed: sync.syncNow()
                default: break
                }
            } label: {
                Image(systemName: symbol(sync.phase))
                    .symbolEffect(.pulse, isActive: sync.phase == .syncing || sync.phase == .connecting)
                    .foregroundStyle(tint(sync.phase))
            }
            .help(help(sync))
        }
    }

    private func symbol(_ phase: SyncEngine.Phase) -> String {
        switch phase {
        case .off: "icloud.slash"
        case .connecting, .syncing: "arrow.clockwise.icloud"
        case .idle: "checkmark.icloud"
        case .failed, .needsReconnect: "exclamationmark.icloud"
        case .unavailable: "icloud.slash"
        }
    }

    private func tint(_ phase: SyncEngine.Phase) -> Color {
        switch phase {
        case .failed, .needsReconnect: .orange
        default: .secondary
        }
    }

    private func help(_ sync: SyncEngine) -> String {
        switch sync.phase {
        case .off: return "Google Sync is off. Click to sync your channels, loadouts and progress across Macs."
        case .connecting: return "Connecting Google Sync…"
        case .syncing: return "Syncing with Google…"
        case .idle:
            let when = sync.lastSynced.map { "Last synced \($0.formatted(.relative(presentation: .named)))" } ?? "Synced"
            return "\(when)\(sync.account.map { " · \($0)" } ?? ""). Click to sync now."
        case .failed(let message): return "Google Sync failed: \(message) Click to retry."
        case .needsReconnect: return "Google Sync needs reconnecting. Click to reconnect."
        case .unavailable: return ""
        }
    }
}
