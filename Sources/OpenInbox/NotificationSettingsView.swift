import SwiftUI
import UserNotifications

struct NotificationSettingsView: View {
    @ObservedObject var authentication: GoogleOAuth
    @ObservedObject var notifications: GmailNotifications
    @Environment(\.scenePhase) private var scenePhase
    @State private var working = false
    @State private var message: String?
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("macOS permission", value: permissionTitle)
                if notifications.authorization == .notDetermined {
                    Button("Allow Notifications") { requestPermission() }
                        .disabled(working)
                } else if !notifications.canDeliver {
                    Button("Open Notification Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
                Toggle("Notify me about new inbox mail", isOn: Binding(
                    get: { notifications.enabled },
                    set: { notifications.setEnabled($0) }
                ))
                .disabled(!notifications.canDeliver)
                Button("Send Test Notification") { testNotification() }
                    .disabled(!notifications.canDeliver || working)
            } header: {
                Text("Notifications")
            } footer: {
                Text("Mail updates automatically while Open Inbox is running. Alerts show a count.")
            }
            if !authentication.accounts.isEmpty {
                Section("Accounts") {
                    ForEach(authentication.accounts) { account in
                        Toggle(account.email, isOn: Binding(
                            get: { notifications.accountEnabled(account.id) },
                            set: { notifications.setAccountEnabled(account.id, $0) }
                        ))
                    }
                }
            }
            if let message { Text(message).foregroundStyle(.secondary) }
            if let problem { Text(problem).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .frame(minWidth: 440, idealWidth: 480, maxWidth: 565, minHeight: 280)
        .task { await notifications.refreshAuthorization() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { Task { await notifications.refreshAuthorization() } }
        }
    }

    private var permissionTitle: String {
        if notifications.canDeliver { return "Allowed" }
        if notifications.authorization == .denied { return "Blocked in System Settings" }
        return "Not requested"
    }

    private func requestPermission() {
        perform {
            try await notifications.requestPermission()
            if notifications.canDeliver { notifications.setEnabled(true) }
        }
    }

    private func testNotification() {
        perform {
            try await notifications.testNotification()
            message = "Test alert sent to macOS Notification Center."
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        working = true
        message = nil
        problem = nil
        Task {
            defer { working = false }
            do { try await action() }
            catch { problem = error.localizedDescription }
        }
    }
}
