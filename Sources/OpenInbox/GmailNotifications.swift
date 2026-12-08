import Combine
import CryptoKit
import Foundation
import UserNotifications

struct GmailInboxChange: Equatable, Sendable {
    let id: UUID
    let accountIDs: Set<String>
}

@MainActor
final class GmailNotifications: ObservableObject {
    @Published private(set) var authorization: UNAuthorizationStatus = .notDetermined
    @Published private(set) var enabled: Bool
    @Published private(set) var accountPreferences: [String: Bool]
    @Published private(set) var inboxChange: GmailInboxChange?

    private static let enabledPreference = "gmailNotifications.enabled"
    private static let accountsPreference = "gmailNotifications.accountPreferences"
    private let defaults: UserDefaults
    private let center: UNUserNotificationCenter
    private let foregroundDelegate = ForegroundDelivery()

    private var pollingTask: Task<Void, Never>?
    private var historyCursors: [String: String] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: Self.enabledPreference)
        accountPreferences = defaults.dictionary(forKey: Self.accountsPreference) as? [String: Bool] ?? [:]
        center = .current()
        center.delegate = foregroundDelegate
    }

    deinit {
        pollingTask?.cancel()
    }

    var canDeliver: Bool {
        authorization == .authorized || authorization == .provisional
    }

    func start(using authentication: GoogleOAuth) {
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self, weak authentication] in
            let clock = ContinuousClock()
            while !Task.isCancelled, let authentication {
                let nextPoll = clock.now.advanced(by: .seconds(45))
                await self?.poll(using: authentication)
                do {
                    try await clock.sleep(until: nextPoll)
                } catch {
                    return
                }
            }
        }
    }

    func refreshAuthorization() async {
        let status = await center.notificationSettings().authorizationStatus
        guard !Task.isCancelled, authorization != status else { return }
        authorization = status
    }

    func requestPermission() async throws {
        _ = try await center.requestAuthorization(options: [.alert, .sound])
        await refreshAuthorization()
        guard canDeliver else { throw NotificationError.permissionRequired }
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        enabled = value
        defaults.set(value, forKey: Self.enabledPreference)
    }

    func accountEnabled(_ id: String) -> Bool {
        accountPreferences[Self.preferenceID(id)] ?? true
    }

    func setAccountEnabled(_ id: String, _ enabled: Bool) {
        guard enabled != accountEnabled(id) else { return }
        accountPreferences[Self.preferenceID(id)] = enabled
        defaults.set(accountPreferences, forKey: Self.accountsPreference)
    }

    func testNotification() async throws {
        await refreshAuthorization()
        guard canDeliver else { throw NotificationError.permissionRequired }
        try await deliver(title: "Open Inbox", body: "Test notification")
    }

    private func poll(using authentication: GoogleOAuth) async {
        let accounts = authentication.accounts
        let accountIDs = Set(accounts.map(\.id))
        historyCursors = historyCursors.filter { accountIDs.contains($0.key) }
        let alertAccounts = enabled ? accountIDs.filter { accountEnabled($0) } : []
        var newMessageCounts: [String: Int] = [:]
        var rebaselinedAccounts = Set<String>()

        for account in accounts {
            guard !Task.isCancelled else { return }
            let previous = historyCursors[account.id]
            do {
                let (history, rebaselined) = try await history(
                    for: account.id, since: previous, using: authentication
                )
                guard !Task.isCancelled else { return }
                guard authentication.accounts.contains(where: { $0.id == account.id }) else { continue }
                historyCursors[account.id] = history.latestHistoryID
                if rebaselined { rebaselinedAccounts.insert(account.id) }
                if let previous, previous != history.latestHistoryID, !history.newMessageIDs.isEmpty {
                    newMessageCounts[account.id] = history.newMessageIDs.count
                }
            } catch {
                // Keep the last recorded cursor so the next poll can retry this account.
                continue
            }
        }

        let connected = Set(authentication.accounts.map(\.id))
        let changedAccounts = Set(newMessageCounts.keys).intersection(connected)
        let accountsToRefresh = changedAccounts.union(rebaselinedAccounts.intersection(connected))
        guard !accountsToRefresh.isEmpty else { return }
        inboxChange = GmailInboxChange(id: UUID(), accountIDs: accountsToRefresh)

        guard enabled, !changedAccounts.isDisjoint(with: alertAccounts) else { return }
        await refreshAuthorization()
        guard !Task.isCancelled, enabled, canDeliver else { return }
        let stillConnected = Set(authentication.accounts.map(\.id))
        let count = changedAccounts.intersection(alertAccounts).intersection(stillConnected)
            .filter { accountEnabled($0) }.reduce(0) { $0 + (newMessageCounts[$1] ?? 0) }
        guard count > 0 else { return }

        do {
            let message = count == 1 ? "1 new inbox message." : "\(count) new inbox messages."
            try await deliver(title: "Gmail", body: message)
        } catch {
            // Inbox refresh has already been published. Do not replay these changes as alerts.
        }
    }

    private func history(
        for id: String, since previous: String?, using authentication: GoogleOAuth
    ) async throws -> (GmailInboxHistory, rebaselined: Bool) {
        let token = try await authentication.accessToken(for: id)
        do {
            return try await history(using: GmailClient(accessToken: token), since: previous)
        } catch GmailClientError.unauthorized {
            let renewed = try await authentication.accessToken(for: id, forceRefresh: true)
            return try await history(using: GmailClient(accessToken: renewed), since: previous)
        }
    }

    private func history(
        using client: GmailClient, since previous: String?
    ) async throws -> (GmailInboxHistory, rebaselined: Bool) {
        if let previous {
            do {
                return (try await client.history(startingAt: previous), false)
            } catch GmailClientError.historyExpired {
                // Start from the current mailbox state when Google no longer has the older history.
            }
        }
        guard let baseline = try await client.profile().historyID, !baseline.isEmpty else {
            throw GmailClientError.invalidResponse
        }
        return (GmailInboxHistory(newMessageIDs: [], latestHistoryID: baseline), true)
    }

    private func deliver(title: String, body: String) async throws {
        try Task.checkCancellation()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try await center.add(request)
    }

    private static func preferenceID(_ id: String) -> String {
        Data(SHA256.hash(data: Data(id.utf8))).base64EncodedString()
    }

    private final class ForegroundDelivery: NSObject, UNUserNotificationCenterDelegate {
        func userNotificationCenter(
            _ center: UNUserNotificationCenter, willPresent notification: UNNotification
        ) async -> UNNotificationPresentationOptions {
            [.banner, .list, .sound]
        }
    }

    private enum NotificationError: LocalizedError {
        case permissionRequired

        var errorDescription: String? {
            "Allow notifications for Open Inbox in System Settings."
        }
    }
}
