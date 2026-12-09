import SwiftUI

@main
struct OpenInboxMobileApp: App {
    var body: some Scene {
        WindowGroup {
            MobileInboxView()
                .tint(MobileTheme.accent)
        }
    }
}
