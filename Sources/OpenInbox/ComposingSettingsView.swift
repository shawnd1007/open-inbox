import CryptoKit
import SwiftUI

enum ComposeDefaults {
    static let key = "compose.defaultSender"

    static func accountKey(_ account: GoogleAccount) -> String {
        Data(SHA256.hash(data: Data(account.id.utf8))).base64EncodedString()
    }
}

struct ComposingSettingsView: View {
    @ObservedObject var authentication: GoogleOAuth
    @AppStorage(ComposeDefaults.key) private var defaultSender = ""

    var body: some View {
        Form {
            Section {
                Picker("Default From", selection: selection) {
                    Text("Automatic").tag("")
                    ForEach(authentication.accounts) { account in
                        Text(account.email).tag(ComposeDefaults.accountKey(account))
                    }
                }
                .disabled(authentication.accounts.isEmpty)
            } header: {
                Text("New messages")
            } footer: {
                Text("Automatic uses the current account when possible. You can always change From on a new message.")
            }
        }
        .formStyle(.grouped)
    }

    private var selection: Binding<String> {
        Binding(
            get: {
                authentication.accounts.contains { ComposeDefaults.accountKey($0) == defaultSender } ? defaultSender : ""
            },
            set: { defaultSender = $0 }
        )
    }
}
