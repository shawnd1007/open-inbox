import Foundation
import Combine

struct GmailRequest: Hashable {
    let accounts: [GoogleAccount]
    let labelIDs: [String]
    let query: String
}

struct GmailConversationID: Hashable, Sendable {
    let account: String
    let thread: String
}

struct GmailConversation: Identifiable, Sendable {
    let account: GoogleAccount
    let reference: GmailThreadReference
    let metadata: GmailThread?
    let preferDrafts: Bool

    init(account: GoogleAccount, reference: GmailThreadReference, metadata: GmailThread?, preferDrafts: Bool = false) {
        self.account = account
        self.reference = reference
        self.metadata = metadata
        self.preferDrafts = preferDrafts
    }

    var id: GmailConversationID {
        GmailConversationID(account: account.id, thread: reference.id)
    }

    var latestMessage: GmailMessage? { metadata?.latestMessage(preferDrafts: preferDrafts) }

    var subject: String { latestMessage?.subject ?? "(No subject)" }

    var sender: String { displayName(latestMessage?.from ?? account.email) }

    var date: Date? { latestMessage?.date }

    var snippet: String {
        guard let latestMessage else { return reference.snippet ?? "" }
        if let snippet = latestMessage.snippet, !snippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return snippet
        }
        return latestMessage.plainText?.prefix(240).split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
    }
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

private extension GmailLabel {
    func replacingUnreadCounts(messages: Int?, threads: Int?) -> GmailLabel {
        GmailLabel(
            id: id, name: name, type: type, color: color,
            labelListVisibility: labelListVisibility, messageListVisibility: messageListVisibility,
            messagesUnread: messages, threadsUnread: threads
        )
    }
}

@MainActor
final class GmailMailbox: ObservableObject {
    enum BulkAction: Sendable {
        case archive, moveToInbox, trash, restore, markRead, markUnread
        case star(Bool)
        case labels(add: [String], remove: [String])
    }

    struct BulkFailure: Identifiable, Sendable {
        let id: GmailConversationID
        let subject: String
        let message: String
    }

    struct BulkResult: Sendable {
        let succeeded: [GmailConversationID]
        let failed: [BulkFailure]
    }

    let recipientDirectory = RecipientDirectory()

    @Published private(set) var conversations: [GmailConversation] = []
    @Published private(set) var labels: [String: [GmailLabel]] = [:]
    @Published private(set) var errors: [String] = []
    @Published private(set) var loading = false
    @Published private(set) var nextPageTokens: [String: String] = [:]

    private var activeRequest: GmailRequest?
    private var generation = UUID()
    private var changedRowsDuringFetch: [GmailConversationID: ProtectedConversation] = [:]
    private var changedLabelsDuringFetch: [String: Set<String>] = [:]
    private var disconnectedAccountsDuringFetch: Set<String> = []
    private var accountGenerations: [String: UUID] = [:]
    private var pendingWrites: [GmailConversationID: PendingWrite] = [:]
    private var countRefreshes: [String: [String: UUID]] = [:]

    private struct PendingWrite {
        let id: UUID
        let task: Task<Set<String>, Error>
    }

    private struct BulkOutcome: Sendable {
        let index: Int
        let affectedLabels: Set<String>
        let failure: BulkFailure?
    }

    private struct ProtectedConversation {
        let row: GmailConversation
        let knownMessageIDs: Set<String>
    }

    func isShowing(_ request: GmailRequest?) -> Bool {
        request != nil && activeRequest == request
    }

    func reset() {
        generation = UUID()
        activeRequest = nil
        changedRowsDuringFetch.removeAll()
        conversations = []
        errors = []
        nextPageTokens = [:]
        loading = false
    }

    func forgetAccount(_ accountID: String) {
        accountGenerations[accountID] = UUID()
        disconnectedAccountsDuringFetch.insert(accountID)
        conversations.removeAll { $0.account.id == accountID }
        nextPageTokens[accountID] = nil
        labels[accountID] = nil
        countRefreshes[accountID] = nil
        recipientDirectory.remove(accountID: accountID)
    }

    func reload(_ request: GmailRequest, with authentication: GoogleOAuth) async {
        if activeRequest == request {
            generation = UUID()
        } else {
            reset()
        }
        activeRequest = request
        await fetch(request, accounts: request.accounts, mode: .replace, with: authentication)
    }

    func loadMore(_ request: GmailRequest, with authentication: GoogleOAuth) async {
        guard request == activeRequest, !loading else { return }
        let accounts = request.accounts.filter { nextPageTokens[$0.id] != nil }
        await fetch(request, accounts: accounts, mode: .append, with: authentication)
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
        await fetch(request, accounts: affected, mode: .arrivals, with: authentication)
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
        let affected = try await writeTrash(trashed, on: conversation, with: authentication)
        refreshLabelCounts(affected, for: conversation.account, with: authentication)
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
        let affected = try await writeLabels(on: row, add: add, remove: remove, with: authentication)
        refreshLabelCounts(affected, for: row.account, with: authentication)
    }

    func performBulk(
        _ action: BulkAction, on rows: [GmailConversation], with authentication: GoogleOAuth
    ) async -> BulkResult {
        var seenIDs: Set<GmailConversationID> = []
        let selected = rows.filter { seenIDs.insert($0.id).inserted }
        if case .labels = action, Set(selected.map(\.account.id)).count > 1 {
            return BulkResult(succeeded: [], failed: selected.map {
                BulkFailure(id: $0.id, subject: $0.subject, message: "Choose conversations from one Gmail account to change labels.")
            })
        }

        let owners = accountGenerations
        let outcomes = await withTaskGroup(of: BulkOutcome.self) { group in
            func enqueue(_ index: Int) {
                let row = selected[index]
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let affected = try await self.write(
                            action, on: row, accountGeneration: owners[row.account.id], with: authentication
                        )
                        return BulkOutcome(index: index, affectedLabels: affected, failure: nil)
                    } catch {
                        let message = error is CancellationError ? "This action was canceled." : error.localizedDescription
                        return BulkOutcome(
                            index: index, affectedLabels: [],
                            failure: BulkFailure(id: row.id, subject: row.subject, message: message)
                        )
                    }
                }
            }

            var remaining = selected.indices.makeIterator()
            for _ in 0..<min(4, selected.count) {
                if let index = remaining.next() { enqueue(index) }
            }
            var collected: [BulkOutcome] = []
            while let outcome = await group.next() {
                collected.append(outcome)
                if let index = remaining.next() { enqueue(index) }
            }
            return collected.sorted { $0.index < $1.index }
        }

        var succeeded: [GmailConversationID] = []
        var failed: [BulkFailure] = []
        var counts: [GoogleAccount: Set<String>] = [:]
        for outcome in outcomes {
            if let failure = outcome.failure {
                failed.append(failure)
            } else {
                let row = selected[outcome.index]
                succeeded.append(row.id)
                counts[row.account, default: []].formUnion(outcome.affectedLabels)
            }
        }
        for (account, affected) in counts where accountGenerations[account.id] == owners[account.id] {
            refreshLabelCounts(affected, for: account, with: authentication)
        }
        return BulkResult(succeeded: succeeded, failed: failed)
    }

    private func write(
        _ action: BulkAction, on row: GmailConversation, accountGeneration: UUID?, with authentication: GoogleOAuth
    ) async throws -> Set<String> {
        guard accountGenerations[row.account.id] == accountGeneration else { throw CancellationError() }
        let add: [String]
        let remove: [String]
        switch action {
        case .trash: return try await writeTrash(true, on: row, with: authentication)
        case .restore: return try await writeTrash(false, on: row, with: authentication)
        case .archive: (add, remove) = ([], ["INBOX"])
        case .moveToInbox: (add, remove) = (["INBOX"], [])
        case .markRead: (add, remove) = ([], ["UNREAD"])
        case .markUnread: (add, remove) = (["UNREAD"], [])
        case .star(let enabled): (add, remove) = enabled ? (["STARRED"], []) : ([], ["STARRED"])
        case .labels(let added, let removed): (add, remove) = (added, removed)
        }
        return try await writeLabels(on: row, add: add, remove: remove, with: authentication)
    }

    private func writeTrash(
        _ trashed: Bool, on row: GmailConversation, with authentication: GoogleOAuth
    ) async throws -> Set<String> {
        try await mutate(
            row, add: trashed ? ["TRASH"] : [], remove: trashed ? ["INBOX"] : ["TRASH"],
            with: authentication
        ) { client in
            if trashed { return try await client.trashThread(id: row.reference.id) }
            return try await client.restoreThread(id: row.reference.id)
        }
    }

    private func writeLabels(
        on row: GmailConversation, add: [String], remove: [String], with authentication: GoogleOAuth
    ) async throws -> Set<String> {
        guard !add.isEmpty || !remove.isEmpty else { return [] }
        return try await mutate(row, add: Set(add), remove: Set(remove), with: authentication) { client in
            try await client.updateLabels(threadID: row.reference.id, add: add, remove: remove)
        }
    }

    private func mutate(
        _ row: GmailConversation, add: Set<String>, remove: Set<String>, with authentication: GoogleOAuth,
        operation: @escaping (GmailClient) async throws -> GmailThread
    ) async throws -> Set<String> {
        try Task.checkCancellation()
        let id = UUID()
        let accountGeneration = accountGenerations[row.account.id]
        let previous = pendingWrites[row.id]?.task
        let task = Task<Set<String>, Error> { @MainActor [weak self] in
            if let previous { _ = await previous.result }
            guard let self, self.accountGenerations[row.account.id] == accountGeneration else { throw CancellationError() }
            let startingRow = self.conversations.first { $0.id == row.id } ?? row
            let response = try await Self.authorized(account: row.account, with: authentication, operation: operation)
            guard self.accountGenerations[row.account.id] == accountGeneration,
                  authentication.accounts.contains(where: { $0.id == row.account.id }) else { return [] }
            return self.applyMutation(response, to: startingRow, add: add, remove: remove)
        }
        pendingWrites[row.id] = PendingWrite(id: id, task: task)
        defer { if pendingWrites[row.id]?.id == id { pendingWrites[row.id] = nil } }
        return try await task.value
    }

    private func applyMutation(
        _ response: GmailThread, to startingRow: GmailConversation, add: Set<String>, remove: Set<String>
    ) -> Set<String> {
        let index = conversations.firstIndex { $0.id == startingRow.id }
        let known = index.map { conversations[$0] } ?? startingRow
        let thread = Self.mergeMutation(response, starting: startingRow.metadata, known: known.metadata, add: add, remove: remove)
        let updated = GmailConversation(
            account: known.account, reference: known.reference, metadata: thread, preferDrafts: known.preferDrafts
        )
        if loading {
            let previousIDs = changedRowsDuringFetch[updated.id]?.knownMessageIDs ?? []
            let knownIDs = previousIDs.union(startingRow.metadata?.messages.map(\.id) ?? []).union(thread.messages.map(\.id))
            changedRowsDuringFetch[updated.id] = ProtectedConversation(row: updated, knownMessageIDs: knownIDs)
        }
        if let request = activeRequest, request.accounts.contains(where: { $0.id == updated.account.id }) {
            let membership = Self.membership(of: thread, in: request)
            if let index {
                if membership == .excluded { conversations.remove(at: index) }
                else {
                    conversations[index] = updated
                    if updated.date != known.date { conversations = Self.sorted(conversations) }
                }
            } else if membership == .included {
                conversations = Self.sorted(conversations + [updated])
            }
        }
        let change = add.union(remove)
        let candidateLabels = change.isDisjoint(with: ["UNREAD", "TRASH"]) ? change : known.labelIDs.union(updated.labelIDs).union(change)
        let accountID = updated.account.id
        let affected = candidateLabels.intersection((labels[accountID] ?? []).map(\.id))
        // Older count reads must not win while a bulk action is collecting its final list of touched labels.
        for id in affected { countRefreshes[accountID]?[id] = nil }
        if loading { changedLabelsDuringFetch[accountID, default: []].formUnion(affected) }
        return affected
    }

    private static func mergeMutation(
        _ response: GmailThread, starting: GmailThread?, known: GmailThread?, add: Set<String>, remove: Set<String>
    ) -> GmailThread {
        let messages = known?.messages ?? []
        let byID = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { _, later in later })
        let received = response.messages.isEmpty ? messages : response.messages
        var merged = received.map { message in
            let base = byID[message.id] ?? message
            if !response.messages.isEmpty && message.hasLabelIDs {
                return base.replacingLabelIDs(message.labelIDs)
            }
            let labels = Set(base.labelIDs).union(add).subtracting(remove)
            return base.replacingLabelIDs(labels.sorted())
        }

        // Keep any newer messages a parallel read discovered after this write started.
        let receivedIDs = Set(received.map(\.id))
        let startingIDs = Set(starting?.messages.map(\.id) ?? [])
        merged += messages.filter { !receivedIDs.contains($0.id) && !startingIDs.contains($0.id) }
        return GmailThread(id: response.id, messages: merged)
    }

    private enum Membership {
        case included, excluded, uncertain
    }

    private static func membership(of thread: GmailThread, in request: GmailRequest) -> Membership {
        guard !thread.messages.isEmpty else { return .uncertain }
        let query = request.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let queryLabels = ["is:unread": "UNREAD", "is:starred": "STARRED", "in:inbox": "INBOX",
                           "in:sent": "SENT", "in:drafts": "DRAFT"]
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let simpleConjunction = !terms.contains("or") && !query.contains(where: { "\"{}()".contains($0) })
        let recognizedLabels = simpleConjunction ? terms.compactMap { queryLabels[$0] } : []
        let required = Set(request.labelIDs + recognizedLabels)
        let junk: Set<String> = ["TRASH", "SPAM"]
        let includeJunk = !junk.isDisjoint(with: request.labelIDs)
        let candidates = thread.messages.map { Set($0.labelIDs) }.filter { includeJunk || $0.isDisjoint(with: junk) }
        let union = candidates.reduce(into: Set<String>()) { $0.formUnion($1) }
        guard !candidates.isEmpty, required.isSubset(of: union) else { return .excluded }
        guard terms.count == recognizedLabels.count,
              candidates.contains(where: { required.isSubset(of: $0) }) else { return .uncertain }
        return .included
    }

    private func refreshLabelCounts(_ affected: Set<String>, for account: GoogleAccount, with authentication: GoogleOAuth) {
        let ids = (labels[account.id] ?? []).map(\.id).filter { affected.contains($0) }
        guard !ids.isEmpty else { return }
        let revision = UUID()
        for id in ids { countRefreshes[account.id, default: [:]][id] = revision }
        if loading { changedLabelsDuringFetch[account.id, default: []].formUnion(ids) }
        Task { [weak self] in
            for id in ids {
                guard let self, self.countRefreshes[account.id]?[id] == revision else { continue }
                let remote = try? await Self.authorized(account: account, with: authentication) { try await $0.label(id: id) }
                guard self.countRefreshes[account.id]?[id] == revision else { continue }
                self.countRefreshes[account.id]?[id] = nil
                guard let remote, var cached = self.labels[account.id],
                      let index = cached.firstIndex(where: { $0.id == id }) else { continue }
                let prior = cached[index]
                let updated = prior.replacingUnreadCounts(
                    messages: remote.messagesUnread ?? prior.messagesUnread,
                    threads: remote.threadsUnread ?? prior.threadsUnread
                )
                guard updated != prior else { continue }
                if self.loading { self.changedLabelsDuringFetch[account.id, default: []].insert(id) }
                cached[index] = updated
                self.labels[account.id] = cached
            }
        }
    }

    func createLabel(_ name: String, for account: GoogleAccount, with authentication: GoogleOAuth) async throws {
        let owner = accountGenerations[account.id]
        let updated = try await Self.authorized(account: account, with: authentication) { client in
            try await client.createLabel(name: name)
        }
        guard accountGenerations[account.id] == owner else { return }
        storeLabel(updated, for: account)
    }

    func editLabel(
        _ id: String, for account: GoogleAccount, name: String?, style: GmailLabelStyle?,
        with authentication: GoogleOAuth
    ) async throws {
        let owner = accountGenerations[account.id]
        let updated = try await Self.authorized(account: account, with: authentication) { client in
            try await client.editLabel(
                id: id, name: name, textColor: style?.textColor, backgroundColor: style?.backgroundColor,
                sidebarVisibility: style?.sidebarVisibility, messageVisibility: style?.messageVisibility
            )
        }
        guard accountGenerations[account.id] == owner else { return }
        storeLabel(updated, for: account)
    }

    func deleteLabel(_ id: String, for account: GoogleAccount, with authentication: GoogleOAuth) async throws {
        let owner = accountGenerations[account.id]
        try await Self.authorized(account: account, with: authentication) { client in
            try await client.deleteLabel(id: id)
        }
        guard accountGenerations[account.id] == owner else { return }
        if loading { changedLabelsDuringFetch[account.id, default: []].insert(id) }
        countRefreshes[account.id]?[id] = nil
        labels[account.id]?.removeAll { $0.id == id }
    }

    private func storeLabel(_ label: GmailLabel, for account: GoogleAccount) {
        if loading { changedLabelsDuringFetch[account.id, default: []].insert(label.id) }
        var items = labels[account.id] ?? []
        if let index = items.firstIndex(where: { $0.id == label.id }) {
            let prior = items[index]
            items[index] = label.replacingUnreadCounts(
                messages: label.messagesUnread ?? prior.messagesUnread, threads: label.threadsUnread ?? prior.threadsUnread
            )
        } else {
            items.append(label)
        }
        labels[account.id] = items
    }

    private enum FetchMode {
        case replace, append, arrivals
    }

    private func fetch(
        _ request: GmailRequest, accounts: [GoogleAccount], mode: FetchMode, with authentication: GoogleOAuth
    ) async {
        guard !accounts.isEmpty, !Task.isCancelled else { return }
        let currentGeneration = generation
        changedRowsDuringFetch.removeAll()
        changedLabelsDuringFetch.removeAll()
        disconnectedAccountsDuringFetch.removeAll()
        loading = true
        defer {
            if currentGeneration == generation {
                changedRowsDuringFetch.removeAll()
                loading = false
            }
        }

        let results = await withTaskGroup(of: AccountResult.self, returning: [AccountResult].self) { group in
            for account in accounts {
                let token = mode == .append ? nextPageTokens[account.id] : nil
                group.addTask {
                    await Self.fetchAccount(
                        account, request: request, pageToken: token,
                        includeLabels: mode == .replace, with: authentication
                    )
                }
            }
            var collected: [AccountResult] = []
            for await result in group {
                guard currentGeneration == generation, !Task.isCancelled else {
                    group.cancelAll()
                    return []
                }
                collected.append(result)
            }
            return collected
        }

        guard currentGeneration == generation, !Task.isCancelled else { return }
        // Start from current state, including actions that succeeded while the read was in flight.
        let existing = Dictionary(uniqueKeysWithValues: conversations.map { ($0.id, $0) })
        var merged = existing
        var newTokens = nextPageTokens
        var newErrors: [String] = []
        var receivedPage = false
        let connected = Set(authentication.accounts.map(\.id))
        for result in results {
            let accountID = result.account.id
            guard connected.contains(accountID), !disconnectedAccountsDuringFetch.contains(accountID) else { continue }
            if let accountLabels = result.labels {
                let protected = changedLabelsDuringFetch[accountID] ?? []
                let unaffected = accountLabels.filter { !protected.contains($0.id) }
                let edited = (labels[accountID] ?? []).filter { protected.contains($0.id) }
                labels[accountID] = unaffected + edited
            }
            if let error = result.error { newErrors.append("\(result.account.email) — \(error)") }
            guard let page = result.page else { continue }
            receivedPage = true
            recipientDirectory.ingest(page.rows.compactMap(\.metadata), accountID: accountID)
            if mode == .replace {
                merged = merged.filter { $0.key.account != accountID || changedRowsDuringFetch[$0.key] != nil }
            }
            let previousCount = existing.values.filter { $0.account.id == accountID }.count
            if mode != .arrivals || previousCount <= page.rows.count { newTokens[accountID] = page.nextPageToken }
            for row in page.rows {
                if let protected = changedRowsDuringFetch[row.id] {
                    if let updated = Self.mergeNewMessages(from: row, into: protected) {
                        let membership = updated.metadata.map { Self.membership(of: $0, in: request) } ?? .uncertain
                        if membership == .included || (membership == .uncertain && merged[row.id] != nil) {
                            merged[row.id] = updated
                        }
                    }
                } else if row.metadata == nil, let previous = existing[row.id], previous.metadata != nil {
                    merged[row.id] = previous
                } else {
                    merged[row.id] = row
                }
            }
        }
        if mode != .arrivals { errors = newErrors.sorted() }
        if receivedPage {
            nextPageTokens = newTokens
            conversations = Self.sorted(Array(merged.values))
        }
    }

    private static func mergeNewMessages(
        from fetched: GmailConversation, into protected: ProtectedConversation
    ) -> GmailConversation? {
        guard let incoming = fetched.metadata, let edited = protected.row.metadata else { return nil }
        let additions = incoming.messages.filter { !protected.knownMessageIDs.contains($0.id) }
        guard !additions.isEmpty else { return nil }
        return GmailConversation(
            account: protected.row.account, reference: fetched.reference,
            metadata: GmailThread(id: edited.id, messages: edited.messages + additions),
            preferDrafts: fetched.preferDrafts
        )
    }

    private static func sorted(_ rows: [GmailConversation]) -> [GmailConversation] {
        rows.sorted { left, right in
            let leftDate = left.date ?? .distantPast
            let rightDate = right.date ?? .distantPast
            if leftDate != rightDate { return leftDate > rightDate }
            if left.id.account != right.id.account { return left.id.account < right.id.account }
            return left.id.thread < right.id.thread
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
                let rows = try await readConversations(
                    page.threads, for: account, preferDrafts: request.labelIDs.contains("DRAFT"), with: client
                )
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
        _ threads: [GmailThreadReference], for account: GoogleAccount, preferDrafts: Bool, with client: GmailClient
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
                            metadata = try await client.thread(id: reference.id, format: .preview)
                        } catch GmailClientError.unauthorized {
                            throw GmailClientError.unauthorized
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            metadata = nil
                        }
                        return GmailConversation(
                            account: account, reference: reference, metadata: metadata, preferDrafts: preferDrafts
                        )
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
