import Foundation
import Combine

struct GmailRequest: Hashable {
    let accounts: [GoogleAccount]
    let labelIDs: [String]
    let query: String
}

struct GmailConversationID: Hashable {
    let account: String
    let thread: String
}

struct GmailConversation: Identifiable {
    let account: GoogleAccount
    let reference: GmailThreadReference
    let metadata: GmailThread?

    var id: GmailConversationID {
        GmailConversationID(account: account.id, thread: reference.id)
    }

    var subject: String {
        metadata?.messages.reversed().compactMap(\.subject).first ?? "(No subject)"
    }

    var sender: String {
        guard let messages = metadata?.messages else { return account.email }
        let latestIncoming = messages.last { !$0.labelIDs.contains("SENT") && !$0.labelIDs.contains("DRAFT") }
        return displayName(latestIncoming?.from ?? messages.last?.from ?? account.email)
    }

    var date: Date? { metadata?.messages.compactMap(\.date).max() }
    var snippet: String { reference.snippet ?? metadata?.messages.last?.snippet ?? "" }
    var count: Int? { metadata?.messages.count }
    var isUnread: Bool { hasLabel("UNREAD") }
    var isStarred: Bool { hasLabel("STARRED") }
    var labelIDs: Set<String> { Set(metadata?.messages.flatMap(\.labelIDs) ?? []) }

    private func hasLabel(_ id: String) -> Bool {
        metadata?.messages.contains { $0.labelIDs.contains(id) } ?? false
    }
}

func displayName(_ address: String) -> String {
    guard let delimiter = address.firstIndex(of: "<"), delimiter > address.startIndex else { return address }
    let name = address[..<delimiter].trimmingCharacters(in: .whitespacesAndNewlines)
    return name.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
}

@MainActor
final class GmailMailbox: ObservableObject {
    let recipientDirectory = RecipientDirectory()

    @Published private(set) var conversations: [GmailConversation] = []
    @Published private(set) var labels: [String: [GmailLabel]] = [:]
    @Published private(set) var errors: [String] = []
    @Published private(set) var loading = false
    @Published private(set) var nextPageTokens: [String: String] = [:]

    private var activeRequest: GmailRequest?
    private var generation = UUID()

    func isShowing(_ request: GmailRequest?) -> Bool {
        request != nil && activeRequest == request
    }

    func reset() {
        generation = UUID()
        activeRequest = nil
        conversations = []
        errors = []
        nextPageTokens = [:]
        loading = false
    }

    func forgetAccount(_ accountID: String) {
        labels[accountID] = nil
        recipientDirectory.remove(accountID: accountID)
    }

    func reload(_ request: GmailRequest, with authentication: GoogleOAuth) async {
        reset()
        activeRequest = request
        await fetch(request, accounts: request.accounts, more: false, with: authentication)
    }

    func loadMore(_ request: GmailRequest, with authentication: GoogleOAuth) async {
        guard request == activeRequest, !loading else { return }
        let accounts = request.accounts.filter { nextPageTokens[$0.id] != nil }
        await fetch(request, accounts: accounts, more: true, with: authentication)
    }

    func refreshNewMail(
        for request: GmailRequest, in accountIDs: Set<String>, with authentication: GoogleOAuth
    ) async {
        let affected = request.accounts.filter { accountIDs.contains($0.id) }
        guard !affected.isEmpty else { return }
        while activeRequest == request, loading {
            do { try await Task.sleep(for: .milliseconds(250)) }
            catch { return }
        }
        guard activeRequest == request, !Task.isCancelled else { return }
        await fetch(request, accounts: affected, more: false, refreshing: true, with: authentication)
    }

    func open(_ conversation: GmailConversation, with authentication: GoogleOAuth) async throws -> GmailThread {
        let thread = try await Self.authorized(account: conversation.account, with: authentication) { client in
            try await client.thread(id: conversation.reference.id)
        }
        if !Task.isCancelled, authentication.accounts.contains(where: { $0.id == conversation.account.id }) {
            recipientDirectory.ingest([thread], accountID: conversation.account.id)
        }
        return thread
    }

    func download(
        _ attachment: GmailAttachment, for account: GoogleAccount, with authentication: GoogleOAuth
    ) async throws -> Data {
        try await Self.authorized(account: account, with: authentication) { client in
            try await client.downloadAttachment(attachment)
        }
    }

    func downloadBody(
        _ part: GmailHTMLPart, for account: GoogleAccount, with authentication: GoogleOAuth
    ) async throws -> String {
        try await Self.authorized(account: account, with: authentication) { client in
            try await client.downloadHTML(part)
        }
    }

    func setTrash(
        _ trashed: Bool, on conversation: GmailConversation, with authentication: GoogleOAuth
    ) async throws {
        _ = try await Self.authorized(account: conversation.account, with: authentication) { client in
            if trashed { return try await client.trashThread(id: conversation.reference.id) }
            return try await client.restoreThread(id: conversation.reference.id)
        }
    }

    func draftID(
        for messageID: String, account: GoogleAccount, with authentication: GoogleOAuth
    ) async throws -> String? {
        try await Self.authorized(account: account, with: authentication) { client in
            try await client.findDraftID(messageID: messageID)
        }
    }

    func changeLabels(
        on row: GmailConversation, add: [String], remove: [String], with authentication: GoogleOAuth
    ) async throws {
        guard !add.isEmpty || !remove.isEmpty else { return }
        let thread = try await Self.authorized(account: row.account, with: authentication) { client in
            try await client.updateLabels(threadID: row.reference.id, add: add, remove: remove)
        }
        if let index = conversations.firstIndex(where: { $0.id == row.id }) {
            conversations[index] = GmailConversation(account: row.account, reference: row.reference, metadata: thread)
        }
    }

    func createLabel(_ name: String, for account: GoogleAccount, with authentication: GoogleOAuth) async throws {
        let updated = try await Self.authorized(account: account, with: authentication) { client in
            try await client.createLabel(name: name)
        }
        storeLabel(updated, for: account)
    }

    func editLabel(
        _ id: String, for account: GoogleAccount, name: String?, style: GmailLabelStyle?,
        with authentication: GoogleOAuth
    ) async throws {
        let updated = try await Self.authorized(account: account, with: authentication) { client in
            try await client.editLabel(
                id: id, name: name, textColor: style?.textColor, backgroundColor: style?.backgroundColor,
                sidebarVisibility: style?.sidebarVisibility, messageVisibility: style?.messageVisibility
            )
        }
        storeLabel(updated, for: account)
    }

    func deleteLabel(_ id: String, for account: GoogleAccount, with authentication: GoogleOAuth) async throws {
        try await Self.authorized(account: account, with: authentication) { client in
            try await client.deleteLabel(id: id)
        }
        labels[account.id]?.removeAll { $0.id == id }
    }

    private func storeLabel(_ label: GmailLabel, for account: GoogleAccount) {
        var items = labels[account.id] ?? []
        items.removeAll { $0.id == label.id }
        items.append(label)
        labels[account.id] = items
    }

    private func fetch(
        _ request: GmailRequest, accounts: [GoogleAccount], more: Bool, refreshing: Bool = false,
        with authentication: GoogleOAuth
    ) async {
        guard !accounts.isEmpty, !Task.isCancelled else { return }
        let currentGeneration = generation
        loading = true
        if !refreshing { errors = [] }
        defer { if currentGeneration == generation { loading = false } }

        var merged = Dictionary(uniqueKeysWithValues: conversations.map { ($0.id, $0) })
        await withTaskGroup(of: AccountResult.self) { group in
            for account in accounts {
                let token = more ? nextPageTokens[account.id] : nil
                group.addTask {
                    await Self.fetchAccount(
                        account, request: request, pageToken: token,
                        includeLabels: !more && !refreshing, with: authentication
                    )
                }
            }
            for await result in group {
                guard currentGeneration == generation, !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                if let accountLabels = result.labels {
                    labels[result.account.id] = accountLabels
                }
                if let page = result.page {
                    if authentication.accounts.contains(where: { $0.id == result.account.id }) {
                        recipientDirectory.ingest(page.rows.compactMap(\.metadata), accountID: result.account.id)
                    }
                    let previousCount = merged.values.filter { $0.account.id == result.account.id }.count
                    if !refreshing || previousCount <= page.rows.count {
                        nextPageTokens[result.account.id] = page.nextPageToken
                    }
                    for row in page.rows {
                        if row.metadata == nil, merged[row.id]?.metadata != nil { continue }
                        merged[row.id] = row
                    }
                }
                if !refreshing, let error = result.error { errors.append("\(result.account.email) — \(error)") }
                conversations = merged.values.sorted { left, right in
                    let leftDate = left.date ?? .distantPast
                    let rightDate = right.date ?? .distantPast
                    if leftDate != rightDate { return leftDate > rightDate }
                    if left.id.account != right.id.account { return left.id.account < right.id.account }
                    return left.id.thread < right.id.thread
                }
            }
        }
    }

    private struct AccountPage {
        let rows: [GmailConversation]
        let nextPageToken: String?
    }

    private struct AccountResult {
        let account: GoogleAccount
        let labels: [GmailLabel]?
        let page: AccountPage?
        let error: String?
    }

    private nonisolated static func fetchAccount(
        _ account: GoogleAccount, request: GmailRequest, pageToken: String?,
        includeLabels: Bool, with authentication: GoogleOAuth
    ) async -> AccountResult {
        do {
            return try await authorized(account: account, with: authentication) { client in
                let page = try await client.threads(
                    labelIDs: request.labelIDs, query: request.query, pageToken: pageToken
                )
                async let labelResult = readLabels(with: client, include: includeLabels)
                let rows = try await readConversations(page.threads, for: account, with: client)
                let (labels, labelError) = try await labelResult
                return AccountResult(
                    account: account, labels: labels,
                    page: AccountPage(rows: rows, nextPageToken: page.nextPageToken),
                    error: labelError
                )
            }
        } catch {
            return AccountResult(account: account, labels: nil, page: nil, error: error.localizedDescription)
        }
    }

    private nonisolated static func readLabels(
        with client: GmailClient, include: Bool
    ) async throws -> ([GmailLabel]?, String?) {
        guard include else { return (nil, nil) }
        do {
            let listed = try await client.labels().filter { $0.type == "user" }
            var complete: [GmailLabel] = []
            for start in stride(from: 0, to: listed.count, by: 6) {
                try Task.checkCancellation()
                let batch = listed[start..<min(start + 6, listed.count)]
                let details = try await withThrowingTaskGroup(of: GmailLabel.self) { group in
                    for label in batch {
                        group.addTask {
                            do {
                                return try await client.label(id: label.id)
                            } catch GmailClientError.unauthorized {
                                throw GmailClientError.unauthorized
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                return label
                            }
                        }
                    }
                    var details: [GmailLabel] = []
                    for try await label in group { details.append(label) }
                    return details
                }
                complete.append(contentsOf: details)
            }
            return (complete, nil)
        } catch GmailClientError.unauthorized {
            throw GmailClientError.unauthorized
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (nil, "Labels could not load. \(error.localizedDescription)")
        }
    }

    private nonisolated static func readConversations(
        _ threads: [GmailThreadReference], for account: GoogleAccount, with client: GmailClient
    ) async throws -> [GmailConversation] {
        var rows: [GmailConversation] = []
        for start in stride(from: 0, to: threads.count, by: 4) {
            try Task.checkCancellation()
            let batch = threads[start..<min(start + 4, threads.count)]
            let resolved = try await withThrowingTaskGroup(of: GmailConversation.self) { group in
                for reference in batch {
                    group.addTask {
                        let metadata: GmailThread?
                        do {
                            metadata = try await client.thread(id: reference.id, format: .metadata)
                        } catch GmailClientError.unauthorized {
                            throw GmailClientError.unauthorized
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            metadata = nil
                        }
                        return GmailConversation(account: account, reference: reference, metadata: metadata)
                    }
                }
                var resolved: [GmailConversation] = []
                for try await row in group { resolved.append(row) }
                return resolved
            }
            rows.append(contentsOf: resolved)
        }
        return rows
    }

    private nonisolated static func authorized<T>(
        account: GoogleAccount, with authentication: GoogleOAuth,
        operation: (GmailClient) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let token = try await authentication.accessToken(for: account.id)
        do {
            return try await operation(GmailClient(accessToken: token))
        } catch GmailClientError.unauthorized {
            try Task.checkCancellation()
            let refreshed = try await authentication.accessToken(for: account.id, forceRefresh: true)
            return try await operation(GmailClient(accessToken: refreshed))
        }
    }
}
