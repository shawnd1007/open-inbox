import SwiftUI

@main
struct OpenInboxApp: App {
    @StateObject private var authentication = GoogleOAuth(
        sampleOnly: Bundle.main.object(forInfoDictionaryKey: "OpenInboxSampleOnly") as? Bool == true ||
            CommandLine.arguments.contains("--sample-only")
    )
    @StateObject private var notifications = GmailNotifications()
    @StateObject private var composeWindows = ComposeWindowManager()
    @StateObject private var accountColors = AccountColors()
    @State private var showingShortcuts = false

    var body: some Scene {
        Window("Open Inbox", id: "mailbox") {
            MailboxWindow(
                authentication: authentication, notifications: notifications, accountColors: accountColors,
                composeWindows: composeWindows, showingShortcuts: $showingShortcuts
            )
                .frame(minWidth: 860, minHeight: 570)
                .onAppear { notifications.start(using: authentication) }
        }
        .defaultSize(width: 1160, height: 730)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .help) {
                Button("Keyboard Shortcuts") { showingShortcuts = true }
            }
        }

        Settings {
            TabView {
                AccountColorSettingsView(authentication: authentication, accountColors: accountColors)
                    .tabItem { Label("Accounts", systemImage: "person.crop.circle") }
                NotificationSettingsView(authentication: authentication, notifications: notifications)
                    .tabItem { Label("Notifications", systemImage: "bell") }
                ComposingSettingsView(authentication: authentication)
                    .tabItem { Label("Composing", systemImage: "square.and.pencil") }
            }
            .frame(minWidth: 470, idealWidth: 510, minHeight: 320)
        }
    }
}
