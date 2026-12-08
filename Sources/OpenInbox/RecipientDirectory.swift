import Combine
import Foundation

struct RecipientSuggestion: Identifiable, Hashable, Sendable {
    let name: String
    let email: String

    var id: String { email.lowercased() }
}

@MainActor
final class RecipientDirectory: ObservableObject {
    @Published private var directories: [String: AccountDirectory] = [:]

    private var refreshAfter: [String: Date] = [:]
    private var refreshing: [String: UUID] = [:]

    func loadSample(_ mailbox: Mailbox) {
        var directory = AccountDirectory()
        directory.ownAddresses.insert(Mailbox.sampleAddress)
        for message in mailbox.threads.lazy.flatMap(\.messages) where !message.isOutgoing {
            directory.record(RecipientSuggestion(name: message.sender, email: message.address), seenAt: message.date)
        }
        directories[Mailbox.sampleAddress] = directory
    }

    func ingest(_ threads: [GmailThread], accountID: String) {
        guard !threads.isEmpty else { return }
        var directory = directories[accountID] ?? AccountDirectory()
        directory.ownAddresses.insert(accountID.lowercased())

        for message in threads.lazy.flatMap(\.messages) {
            guard !message.labelIDs.contains("DRAFT"), !message.labelIDs.contains("SPAM"),
                  !message.labelIDs.contains("TRASH") else { continue }
            let senders = RecipientAddressList.parse(message.from ?? "")
            if message.labelIDs.contains("SENT") {
                directory.ownAddresses.formUnion(senders.map(\.id))
            }
            let addressed = [message.to, message.cc].compactMap { $0 }.flatMap(RecipientAddressList.parse)
            for candidate in senders + addressed where !directory.ownAddresses.contains(candidate.id) {
                directory.record(candidate, seenAt: message.date ?? .distantPast)
            }
        }

        for id in directory.ownAddresses { directory.entries[id] = nil }
        directory.trim(to: 750)
        if directories[accountID] != directory { directories[accountID] = directory }
    }

    func search(_ query: String, accountID: String, excluding: Set<String>) -> [RecipientSuggestion] {
        guard let directory = directories[accountID] else { return [] }
        let needle = Self.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let words = needle.split(whereSeparator: \.isWhitespace)
        let blocked = directory.ownAddresses.union(excluding.flatMap(RecipientAddressList.parse).map(\.id))

        return directory.entries.values.compactMap { entry -> (entry: Entry, rank: Int)? in
            guard !blocked.contains(entry.recipient.id) else { return nil }
            let name = Self.fold(entry.recipient.name)
            let email = Self.fold(entry.recipient.email)
            if needle.isEmpty || name == needle || email == needle { return (entry, 0) }
            if name.hasPrefix(needle) || email.hasPrefix(needle) { return (entry, 1) }
            let tokens = name.split(whereSeparator: \.isWhitespace)
            if words.allSatisfy({ word in tokens.contains { $0.hasPrefix(word) } }) { return (entry, 2) }
            if words.allSatisfy({ name.contains($0) || email.contains($0) }) { return (entry, 3) }
            return nil
        }.sorted { left, right in
            if left.rank != right.rank { return left.rank < right.rank }
            return left.entry.isMoreRecent(than: right.entry)
        }.prefix(8).map(\.entry.recipient)
    }

    func refresh(for accountID: String, authentication: GoogleOAuth) async {
        guard !Task.isCancelled, refreshing[accountID] == nil,
              (refreshAfter[accountID] ?? .distantPast) <= Date(),
              authentication.accounts.contains(where: { $0.id == accountID }) else { return }

        let generation = UUID()
        refreshing[accountID] = generation
        defer { if refreshing[accountID] == generation { refreshing[accountID] = nil } }

        do {
            let threads: [GmailThread]
            let token = try await authentication.accessToken(for: accountID)
            guard isCurrent(accountID, generation: generation, authentication: authentication) else { return }
            do {
                threads = try await Self.recentSent(using: GmailClient(accessToken: token))
            } catch GmailClientError.unauthorized {
                guard isCurrent(accountID, generation: generation, authentication: authentication) else { return }
                let refreshed = try await authentication.accessToken(for: accountID, forceRefresh: true)
                guard isCurrent(accountID, generation: generation, authentication: authentication) else { return }
                threads = try await Self.recentSent(using: GmailClient(accessToken: refreshed))
            }

            guard isCurrent(accountID, generation: generation, authentication: authentication) else { return }
            ingest(threads, accountID: accountID)
            refreshAfter[accountID] = Date().addingTimeInterval(20 * 60)
        } catch {
            guard isCurrent(accountID, generation: generation, authentication: authentication) else { return }
            refreshAfter[accountID] = Date().addingTimeInterval(60)
        }
    }

    func remove(accountID: String) {
        directories[accountID] = nil
        refreshAfter[accountID] = nil
        refreshing[accountID] = nil
    }

    private func isCurrent(_ accountID: String, generation: UUID, authentication: GoogleOAuth) -> Bool {
        !Task.isCancelled && refreshing[accountID] == generation &&
            authentication.accounts.contains { $0.id == accountID }
    }

    private nonisolated static func recentSent(using client: GmailClient) async throws -> [GmailThread] {
        try Task.checkCancellation()
        let page = try await client.threads(labelIDs: ["SENT"], query: "")
        let ids = page.threads.prefix(16).map(\.id)
        var threads: [GmailThread] = []

        for start in stride(from: 0, to: ids.count, by: 4) {
            try Task.checkCancellation()
            let batch = ids[start..<min(start + 4, ids.count)]
            let loaded = try await withThrowingTaskGroup(of: GmailThread?.self) { group in
                for id in batch {
                    group.addTask {
                        do {
                            return try await client.thread(id: id, format: .metadata)
                        } catch GmailClientError.unauthorized {
                            throw GmailClientError.unauthorized
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            return nil
                        }
                    }
                }
                var loaded: [GmailThread] = []
                for try await thread in group { if let thread { loaded.append(thread) } }
                return loaded
            }
            threads.append(contentsOf: loaded)
        }
        return threads
    }

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private struct Entry: Equatable {
        let recipient: RecipientSuggestion
        let lastSeen: Date

        func isMoreRecent(than other: Entry) -> Bool {
            if lastSeen != other.lastSeen { return lastSeen > other.lastSeen }
            return recipient.id < other.recipient.id
        }
    }

    private struct AccountDirectory: Equatable {
        var entries: [String: Entry] = [:]
        var ownAddresses: Set<String> = []

        mutating func record(_ candidate: RecipientSuggestion, seenAt date: Date) {
            guard let existing = entries[candidate.id] else {
                entries[candidate.id] = Entry(recipient: candidate, lastSeen: date)
                return
            }
            let newest = date >= existing.lastSeen ? candidate : existing.recipient
            let oldest = date >= existing.lastSeen ? existing.recipient : candidate
            let name = newest.name.isEmpty ? oldest.name : newest.name
            entries[candidate.id] = Entry(
                recipient: RecipientSuggestion(name: name, email: newest.email),
                lastSeen: max(date, existing.lastSeen)
            )
        }

        mutating func trim(to limit: Int) {
            guard entries.count > limit else { return }
            let recent = entries.values.sorted { $0.isMoreRecent(than: $1) }.prefix(limit)
            entries = Dictionary(uniqueKeysWithValues: recent.map { ($0.recipient.id, $0) })
        }
    }
}

private enum RecipientAddressList {
    private static let atom = #"[A-Za-z0-9!#$%&'*+/=?^_{}|~-]+"#
    private static let domain = #"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?"#
    private static let address = try! NSRegularExpression(pattern: "\\A\(atom)(?:\\.\(atom))*@\(domain)(?:\\.\(domain))+\\z")

    static func parse(_ list: String) -> [RecipientSuggestion] {
        var values: [RecipientSuggestion] = []
        var token = ""
        var quoted = false
        var inMailbox = false
        var escaped = false
        var commentDepth = 0

        for character in list {
            if escaped {
                if commentDepth == 0 { token.append(character) }
                escaped = false
                continue
            }
            if character == "\\", quoted || commentDepth > 0 {
                if commentDepth == 0 { token.append(character) }
                escaped = true
                continue
            }
            if commentDepth > 0 {
                if character == "(" { commentDepth += 1 }
                if character == ")" { commentDepth -= 1 }
                continue
            }
            if character == "\"" { quoted.toggle() }
            if !quoted {
                switch character {
                case "(":
                    commentDepth += 1
                    continue
                case "<": inMailbox = true
                case ">": inMailbox = false
                case ":" where !inMailbox && !token.contains("@"):
                    token = ""
                    continue
                case "," where !inMailbox, ";" where !inMailbox:
                    if let item = mailbox(token) { values.append(item) }
                    token = ""
                    continue
                default: break
                }
            }
            token.append(character)
        }
        if !quoted, !inMailbox, commentDepth == 0, let item = mailbox(token) { values.append(item) }
        return values
    }

    private static func mailbox(_ value: String) -> RecipientSuggestion? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let email: String
        var name = ""
        if let start = value.lastIndex(of: "<"), value.last == ">" {
            email = value[value.index(after: start)..<value.index(before: value.endIndex)]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            name = value[..<start].trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            email = value
        }
        guard email.utf8.count <= 254, let at = email.firstIndex(of: "@"), email[..<at].utf8.count <= 64,
              address.firstMatch(in: email, range: NSRange(email.startIndex..., in: email)) != nil else { return nil }

        if name.count >= 2 && name.hasPrefix("\"") && name.hasSuffix("\"") {
            name = String(name.dropFirst().dropLast())
                .replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression)
        }
        let readable = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .filter { !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }
        return RecipientSuggestion(name: String(readable.prefix(120)), email: email)
    }
}
