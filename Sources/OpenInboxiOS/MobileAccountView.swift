import SwiftUI

struct MobileAccountView: View {
    @ObservedObject var authentication: GoogleOAuth
    let showingSample: Bool
    let useGmail: () -> Void
    let useSample: () -> Void
    let didDisconnect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var operation: Operation?
    @State private var confirmDisconnect = false
    @State private var disconnectTarget: GoogleAccount?
    @State private var problem: String?

    private enum Operation: Equatable {
        case add(String), reconnect(String)
    }

    var body: some View {
        NavigationStack {
            List {
                connectedAccounts
                availableAccounts
                if let problem = problem ?? authentication.storageError {
                    Section {
                        Label(problem, systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button {
                        useSample()
                    } label: {
                        Label("Open Sample Mailbox", systemImage: "envelope")
                    }
                    .disabled(operation != nil || showingSample)
                } footer: {
                    Text("The sample uses fictional messages and works without signing in.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(MobileTheme.background.ignoresSafeArea())
            .navigationTitle("Accounts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(operation != nil)
                }
            }
            .confirmationDialog(
                "Disconnect Google Account?", isPresented: $confirmDisconnect, titleVisibility: .visible,
                presenting: disconnectTarget
            ) { account in
                Button("Disconnect", role: .destructive) {
                    disconnect(account)
                }
            } message: { account in
                Text("This removes the saved sign-in for \(account.email) from this iPhone.")
            }
        }
        .interactiveDismissDisabled(operation != nil)
    }

    @ViewBuilder
    private var connectedAccounts: some View {
        if !authentication.accounts.isEmpty {
            Section {
                ForEach(authentication.accounts) { account in
                    accountRow(account)
                }
                Button(action: useGmail) {
                    Label("Open Unified Inbox", systemImage: "tray.full")
                }
                .disabled(operation != nil)
            } header: {
                Text("Connected Gmail Accounts")
            } footer: {
                Text("Keep Gmail notifications on to get new-mail alerts while Open Inbox is closed.")
            }
        }
    }

    private func accountRow(_ account: GoogleAccount) -> some View {
        HStack(spacing: 12) {
            MobileAvatar(name: account.email, size: 34)
            Text(account.email)
                .font(.subheadline.weight(.medium))
                .textSelection(.enabled)
            Spacer(minLength: 4)
            if operation == .reconnect(account.id) {
                ProgressView().accessibilityLabel("Reconnecting \(account.email)")
            } else {
                Menu("Manage \(account.email)", systemImage: "ellipsis.circle") {
                    Button("Reconnect", systemImage: "arrow.clockwise") {
                        connect(.reconnect(account.id)) {
                            try await authentication.reconnect(accountID: account.id)
                        }
                    }
                    Button("Disconnect", systemImage: "person.crop.circle.badge.minus", role: .destructive) {
                        disconnectTarget = account
                        confirmDisconnect = true
                    }
                }
                .labelStyle(.iconOnly)
                .disabled(operation != nil)
            }
        }
    }

    @ViewBuilder
    private var availableAccounts: some View {
        let configured = GoogleClientConfiguration.iOSClients()
        let connectedAddresses = Set(authentication.accounts.map { $0.email.lowercased() })
        let available = configured.filter { client in
            client.emailHint.map { !connectedAddresses.contains($0.lowercased()) } ?? true
        }

        if configured.isEmpty {
            Section("Google Sign-In") {
                Label("Setup Required", systemImage: "person.crop.circle.badge.plus")
                Text("Add an iOS OAuth client to the Xcode build to connect Gmail.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } else if !available.isEmpty {
            Section("Add Gmail Account") {
                ForEach(available) { client in
                    connectRow(client)
                }
            }
        }
    }

    private func connectRow(_ client: MobileGoogleClient) -> some View {
        Button {
            connect(.add(client.id)) {
                try await authentication.signIn(configuration: client.configuration, loginHint: client.emailHint)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "person.crop.circle.badge.plus")
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(client.label == "Google" ? "Sign in with Google" : "Connect \(client.label)")
                    if let email = client.emailHint, email.caseInsensitiveCompare(client.label) != .orderedSame {
                        Text(email)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if operation == .add(client.id) {
                    ProgressView().accessibilityLabel("Connecting to Google")
                }
            }
        }
        .disabled(operation != nil)
    }

    private func connect(_ action: Operation, perform: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        operation = action
        problem = nil
        Task {
            defer { operation = nil }
            do {
                try await perform()
                useGmail()
            } catch is CancellationError {
                return
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func disconnect(_ account: GoogleAccount) {
        problem = nil
        do {
            try authentication.removeAccount(account.id)
            didDisconnect(account.id)
        } catch {
            problem = error.localizedDescription
        }
    }
}
