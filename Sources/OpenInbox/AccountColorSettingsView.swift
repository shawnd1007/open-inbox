import SwiftUI

struct AccountColorSettingsView: View {
    @ObservedObject var authentication: GoogleOAuth
    @ObservedObject var accountColors: AccountColors

    var body: some View {
        Form {
            Section {
                if authentication.accounts.isEmpty {
                    Text("Connect a Gmail account to choose its color.")
                        .foregroundStyle(.secondary)
                }
                ForEach(authentication.accounts) { account in
                    Picker(selection: selection(for: account.id)) {
                        Text("Automatic").tag(nil as AccountSwatch?)
                        ForEach(AccountSwatch.allCases) { swatch in
                            Text(swatch.name).tag(Optional(swatch))
                        }
                    } label: {
                        HStack(spacing: 9) {
                            Circle()
                                .fill(accountColors.swatch(for: account.id, among: authentication.accounts).color)
                                .frame(width: 10, height: 10)
                                .accessibilityHidden(true)
                            Text(account.email)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityLabel("Color for \(account.email)")
                }
            } header: {
                Text("Account colors")
            } footer: {
                if !authentication.accounts.isEmpty {
                    Text("Use Automatic to distinguish connected accounts, or choose your own colors.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private func selection(for accountID: String) -> Binding<AccountSwatch?> {
        Binding(
            get: { accountColors.selectedSwatch(for: accountID) },
            set: { accountColors.set($0, for: accountID) }
        )
    }
}
