#if os(iOS)
import AuthenticationServices
import UIKit
#else
import AppKit
import Network
#endif
import Combine
import CryptoKit
import Foundation
import Security

#if os(iOS)
struct MobileGoogleClient: Identifiable {
    let configuration: GoogleClientConfiguration
    let label: String
    let emailHint: String?

    var id: String { configuration.clientID }
}
#endif

struct GoogleClientConfiguration: Codable, Sendable {
    fileprivate let clientID: String
    fileprivate let clientSecret: String?

    private enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case clientSecret = "client_secret"
    }

#if os(iOS)
    static func iOSClients(bundle: Bundle = .main) -> [MobileGoogleClient] {
        let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        let schemes = Set(types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] })
        let keys = [
            (clientID: "GoogleOAuthClientID", email: "GoogleOAuthAccountHint"),
            (clientID: "GoogleOAuthSecondaryClientID", email: "GoogleOAuthSecondaryAccountHint"),
        ]
        var seenClientIDs: Set<String> = []
        return keys.compactMap { key in
            guard let clientID = bundle.object(forInfoDictionaryKey: key.clientID) as? String,
                  let configuration = try? make(clientID: clientID, secret: nil),
                  schemes.contains(configuration.callbackScheme) else {
                return nil
            }
            let email = (bundle.object(forInfoDictionaryKey: key.email) as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard email.isEmpty || (email.contains("@") && !email.contains(where: \.isWhitespace)),
                  seenClientIDs.insert(configuration.clientID).inserted else {
                return nil
            }
            return MobileGoogleClient(
                configuration: configuration,
                label: email.isEmpty ? "Google" : email,
                emailHint: email.isEmpty ? nil : email
            )
        }
    }

    fileprivate var callbackScheme: String {
        clientID.split(separator: ".").reversed().joined(separator: ".")
    }
#else
    private struct DesktopClient: Decodable {
        let installed: GoogleClientConfiguration
    }

    static func read(from url: URL) throws -> Self {
        guard url.isFileURL else { throw GoogleOAuthError.invalidConfiguration }
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw GoogleOAuthError.invalidConfiguration
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let limit = 64 * 1_024
            let data = try file.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw GoogleOAuthError.invalidConfiguration }
            let configuration = try JSONDecoder().decode(DesktopClient.self, from: data).installed
            return try desktop(clientID: configuration.clientID, secret: configuration.clientSecret)
        } catch {
            throw GoogleOAuthError.invalidConfiguration
        }
    }

    static func desktop(clientID: String, secret: String?) throws -> Self {
        try make(clientID: clientID, secret: secret)
    }
#endif

    private static func make(clientID: String, secret: String?) throws -> Self {
        let clientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = secret?.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = ".apps.googleusercontent.com"
        guard clientID.count > suffix.count, clientID.count <= 256, clientID.hasSuffix(suffix),
              clientID.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
              }),
              secret.map({ !$0.isEmpty && $0.utf8.count <= 1_024 && !$0.contains(where: \.isWhitespace) }) ?? true else {
            throw GoogleOAuthError.invalidConfiguration
        }
        return Self(clientID: clientID, clientSecret: secret)
    }
}

struct GoogleAccount: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let email: String
}

@MainActor
final class GoogleOAuth: ObservableObject {
    @Published private(set) var accounts: [GoogleAccount] = []
    @Published private(set) var storageError: String?

    private struct Refresh {
        let id: UUID
        let task: Task<AccessToken, Error>
    }

    private var credentials: [String: StoredGoogleCredential] = [:]
    private var accessTokens: [String: AccessToken] = [:]
    private var refreshes: [String: Refresh] = [:]
    private var isSigningIn = false
    private var keychainReadError: String?
    private let sampleOnly: Bool

    init(sampleOnly: Bool = false) {
        self.sampleOnly = sampleOnly
        if !sampleOnly { reloadStoredAccounts() }
    }

    func reloadStoredAccounts() {
        guard !sampleOnly else { return }
        do {
            let storedAccounts = try GoogleCredentialStore.read()
            for record in storedAccounts.records where credentials[record.account.id] == nil {
                credentials[record.account.id] = record
            }
            keychainReadError = storedAccounts.error?.localizedDescription
            publishAccounts()
        } catch {
            keychainReadError = error.localizedDescription
        }
        storageError = keychainReadError
    }

    func signIn(configuration: GoogleClientConfiguration, loginHint: String? = nil) async throws {
        try await authorize(configuration: configuration, expectedAccount: nil, loginHint: loginHint)
    }

    func reconnect(accountID: String) async throws {
        guard let record = credentials[accountID] else { throw GoogleOAuthError.accountUnavailable }
#if os(iOS)
        let clients = GoogleClientConfiguration.iOSClients()
        let previous = clients.first {
            $0.id == record.configuration.clientID &&
                ($0.emailHint == nil || $0.emailHint?.lowercased() == accountID)
        }
        let hinted = clients.first { $0.emailHint?.lowercased() == accountID }
        let singleUnhinted = clients.count == 1 && clients.first?.emailHint == nil ? clients.first : nil
        guard let client = previous ?? hinted ?? singleUnhinted else {
            throw GoogleOAuthError.accountClientUnavailable
        }
        try await authorize(configuration: client.configuration, expectedAccount: record.account)
#else
        try await authorize(configuration: record.configuration, expectedAccount: record.account)
#endif
    }

    private func authorize(
        configuration: GoogleClientConfiguration, expectedAccount: GoogleAccount?, loginHint: String? = nil
    ) async throws {
        guard !sampleOnly else { throw GoogleOAuthError.sampleOnly }
        guard !isSigningIn else { throw GoogleOAuthError.signInInProgress }
        isSigningIn = true
        defer { isSigningIn = false }

        let state = try GoogleEndpoints.randomValue()
        let verifier = try GoogleEndpoints.randomValue()
        let challenge = GoogleEndpoints.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let makeURL: @MainActor (String) -> URL = { redirectURI in
            GoogleEndpoints.authorizationURL(
                configuration: configuration,
                redirectURI: redirectURI,
                challenge: challenge,
                state: state,
                loginHint: expectedAccount?.email ?? loginHint
            )
        }
#if os(iOS)
        let session = try GoogleMobileAuthorization(scheme: configuration.callbackScheme, expectedState: state)
        let grant = try await session.authorize(makeURL: makeURL)
#else
        let listener = try GoogleRedirectListener(expectedState: state)
        let grant = try await listener.authorize(makeURL: makeURL)
#endif
        let tokens = try await GoogleEndpoints.requestTokens(configuration: configuration, parameters: [
            ("grant_type", "authorization_code"),
            ("code", grant.code),
            ("code_verifier", verifier),
            ("redirect_uri", grant.redirectURI),
        ])
        let email = try await GoogleEndpoints.profileEmail(accessToken: tokens.access.token)
        try Task.checkCancellation()
        let id = email.lowercased()
        if let expectedAccountID = expectedAccount?.id ?? loginHint?.lowercased() {
            guard id == expectedAccountID else { throw GoogleOAuthError.accountMismatch }
        }
        if expectedAccount != nil {
            guard credentials[id] != nil else { throw GoogleOAuthError.accountUnavailable }
        }
        let previous = credentials[id]
        let existingRefreshToken = previous?.configuration.clientID == configuration.clientID &&
            previous?.scope == GoogleEndpoints.scope ? previous?.refreshToken : nil
        guard let refreshToken = tokens.refreshToken ?? existingRefreshToken else {
            throw GoogleOAuthError.missingRefreshToken
        }
        let account = GoogleAccount(id: id, email: email)
        try save(StoredGoogleCredential(
            account: account, configuration: configuration, refreshToken: refreshToken, scope: GoogleEndpoints.scope
        ))
        refreshes.removeValue(forKey: id)?.task.cancel()
        accessTokens[id] = tokens.access
        publishAccounts()
    }

    func accessToken(for accountID: String, forceRefresh: Bool = false) async throws -> String {
        try Task.checkCancellation()
        guard let record = credentials[accountID] else { throw GoogleOAuthError.accountUnavailable }
        guard record.scope == GoogleEndpoints.scope else { throw GoogleOAuthError.scopeUpgradeRequired }
        if forceRefresh {
            accessTokens.removeValue(forKey: accountID)
        } else if let cached = accessTokens[accountID], cached.expiresAt.timeIntervalSinceNow > 60 {
            return cached.token
        }

        let task: Task<AccessToken, Error>
        if let running = refreshes[accountID] {
            task = running.task
        } else {
            let id = UUID()
            task = Task { [weak self] in
                guard let self else { throw GoogleOAuthError.accountUnavailable }
                defer {
                    if self.refreshes[accountID]?.id == id { self.refreshes.removeValue(forKey: accountID) }
                }
                let tokens = try await GoogleEndpoints.requestTokens(configuration: record.configuration, parameters: [
                    ("grant_type", "refresh_token"),
                    ("refresh_token", record.refreshToken),
                ])
                try Task.checkCancellation()
                guard self.refreshes[accountID]?.id == id else { throw GoogleOAuthError.accountUnavailable }
                if let rotated = tokens.refreshToken, rotated != record.refreshToken {
                    try self.save(StoredGoogleCredential(
                        account: record.account, configuration: record.configuration,
                        refreshToken: rotated, scope: record.scope
                    ))
                }
                self.accessTokens[accountID] = tokens.access
                return tokens.access
            }
            refreshes[accountID] = Refresh(id: id, task: task)
        }
        let access = try await task.value
        try Task.checkCancellation()
        guard credentials[accountID] != nil else { throw GoogleOAuthError.accountUnavailable }
        return access.token
    }

    func removeAccount(_ accountID: String) throws {
        do {
            try GoogleCredentialStore.remove(accountID)
        } catch {
            storageError = error.localizedDescription
            throw error
        }
        refreshes.removeValue(forKey: accountID)?.task.cancel()
        credentials.removeValue(forKey: accountID)
        accessTokens.removeValue(forKey: accountID)
        storageError = keychainReadError
        publishAccounts()
    }

    private func save(_ record: StoredGoogleCredential) throws {
        do {
            try GoogleCredentialStore.save(record)
        } catch {
            storageError = error.localizedDescription
            throw error
        }
        credentials[record.account.id] = record
        storageError = keychainReadError
    }

    private func publishAccounts() {
        let updated = credentials.values.map(\.account).sorted {
            $0.email.localizedCaseInsensitiveCompare($1.email) == .orderedAscending
        }
        if updated != accounts { accounts = updated }
    }
}

private struct StoredGoogleCredential: Codable, Sendable {
    let account: GoogleAccount
    let configuration: GoogleClientConfiguration
    let refreshToken: String
    // The initial read-only release stored credentials without a scope.
    let scope: String?
}

private enum GoogleCredentialStore {
    private static let service = "org.openinbox.gmail.oauth"

    struct ReadResult {
        let records: [StoredGoogleCredential]
        let error: GoogleOAuthError?
    }

    static func read() throws -> ReadResult {
        var query = baseQuery
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return ReadResult(records: [], error: nil) }
        guard status == errSecSuccess else { throw GoogleOAuthError.keychain(status) }
        guard let items = result as? [[String: Any]] else { throw GoogleOAuthError.invalidKeychainRecord }

        // Keychain supports reading password data for one match per query.
        var records: [StoredGoogleCredential] = []
        var firstError: GoogleOAuthError?
        for item in items {
            guard let accountID = item[kSecAttrAccount as String] as? String else {
                firstError = firstError ?? .invalidKeychainRecord
                continue
            }
            var itemQuery = baseQuery
            itemQuery[kSecAttrAccount as String] = accountID
            itemQuery[kSecReturnData as String] = true
            var value: CFTypeRef?
            let status = SecItemCopyMatching(itemQuery as CFDictionary, &value)
            if status == errSecItemNotFound { continue }
            guard status == errSecSuccess else {
                firstError = firstError ?? .keychain(status)
                continue
            }
            guard let data = value as? Data,
                  let record = try? JSONDecoder().decode(StoredGoogleCredential.self, from: data),
                  record.account.id == accountID else {
                firstError = firstError ?? .invalidKeychainRecord
                continue
            }
            records.append(record)
        }
        return ReadResult(records: records, error: firstError)
    }

    static func save(_ record: StoredGoogleCredential) throws {
        var query = baseQuery
        query[kSecAttrAccount as String] = record.account.id
        let data = try JSONEncoder().encode(record)
        let updates = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "Open Inbox Gmail (\(record.account.email))"
#if os(iOS)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
#endif
            status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
            }
        }
        guard status == errSecSuccess else { throw GoogleOAuthError.keychain(status) }
    }

    static func remove(_ accountID: String) throws {
        var query = baseQuery
        query[kSecAttrAccount as String] = accountID
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GoogleOAuthError.keychain(status)
        }
    }

    private static var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
    }
}

private struct AccessToken: Sendable {
    let token: String
    let expiresAt: Date
}

private enum GoogleEndpoints {
    static let scope = "https://www.googleapis.com/auth/gmail.modify"
    private static let authorization = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    private static let token = URL(string: "https://oauth2.googleapis.com/token")!
    private static let profile = URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/profile")!
    private static let formCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private struct TokenResponse: Decodable {
        let accessToken: String
        let expiresIn: Int
        let refreshToken: String?
        let scope: String?
        let tokenType: String

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case expiresIn = "expires_in"
            case refreshToken = "refresh_token"
            case tokenType = "token_type"
            case scope
        }
    }

    private struct ErrorResponse: Decodable { let error: String }
    private struct Profile: Decodable { let emailAddress: String }

    static func randomValue() throws -> String {
        var bytes = Data(count: 32)
        let status = bytes.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
        }
        guard status == errSecSuccess else { throw GoogleOAuthError.randomFailure }
        return base64URL(bytes)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func authorizationURL(
        configuration: GoogleClientConfiguration, redirectURI: String, challenge: String, state: String,
        loginHint: String? = nil
    ) -> URL {
        var url = URLComponents(url: authorization, resolvingAgainstBaseURL: false)!
        var query = [
            URLQueryItem(name: "client_id", value: configuration.clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: loginHint == nil ? "consent select_account" : "consent"),
        ]
        if let loginHint { query.append(URLQueryItem(name: "login_hint", value: loginHint)) }
        url.queryItems = query
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return url.url!
    }

    static func requestTokens(
        configuration: GoogleClientConfiguration, parameters: [(String, String)]
    ) async throws -> (access: AccessToken, refreshToken: String?) {
        var values = parameters
        values.append(("client_id", configuration.clientID))
        if let secret = configuration.clientSecret { values.append(("client_secret", secret)) }
        let fields = values.map { name, value in
            name + "=" + (value.addingPercentEncoding(withAllowedCharacters: formCharacters) ?? "")
        }
        var request = URLRequest(url: token)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(fields.joined(separator: "&").utf8)

        let (data, status) = try await send(request)
        guard (200..<300).contains(status) else {
            switch try? JSONDecoder().decode(ErrorResponse.self, from: data).error {
            case "invalid_grant":
                throw GoogleOAuthError.reconnect
            case "invalid_client", "unauthorized_client":
                throw GoogleOAuthError.clientRejected
            default:
                throw GoogleOAuthError.googleResponse(status)
            }
        }
        guard let response = try? JSONDecoder().decode(TokenResponse.self, from: data),
              !response.accessToken.isEmpty, response.expiresIn > 0,
              response.tokenType.caseInsensitiveCompare("Bearer") == .orderedSame else {
            throw GoogleOAuthError.invalidGoogleResponse
        }
        if let granted = response.scope,
           Set(granted.split(whereSeparator: \.isWhitespace).map(String.init)) != [scope] {
            throw GoogleOAuthError.unexpectedScope
        }
        return (AccessToken(token: response.accessToken, expiresAt: Date().addingTimeInterval(TimeInterval(response.expiresIn))),
                response.refreshToken.flatMap { $0.isEmpty ? nil : $0 })
    }

    static func profileEmail(accessToken: String) async throws -> String {
        var request = URLRequest(url: profile)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, status) = try await send(request)
        guard (200..<300).contains(status) else {
            if status == 403 { throw GoogleOAuthError.gmailUnavailable }
            throw GoogleOAuthError.googleResponse(status)
        }
        guard let email = try? JSONDecoder().decode(Profile.self, from: data).emailAddress,
              email.contains("@"), !email.contains(where: \.isWhitespace) else {
            throw GoogleOAuthError.invalidGoogleResponse
        }
        return email
    }

    private static func send(_ request: URLRequest) async throws -> (Data, Int) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw GoogleOAuthError.invalidGoogleResponse }
            return (data, response.statusCode)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            if error.code == .timedOut { throw GoogleOAuthError.networkTimeout }
            throw GoogleOAuthError.connectionFailed
        }
    }
}

private struct GoogleAuthorizationGrant {
    let code: String
    let redirectURI: String
}

#if os(iOS)
@MainActor
private final class GoogleMobileAuthorization: NSObject, ASWebAuthenticationPresentationContextProviding {
    private static let callbackPath = "/oauth2callback"

    private let scheme: String
    private let expectedState: String
    private let anchor: ASPresentationAnchor
    private var session: ASWebAuthenticationSession?
    private var authorization: CheckedContinuation<GoogleAuthorizationGrant, Error>?
    private var timeout: Task<Void, Never>?

    init(scheme: String, expectedState: String) throws {
        guard let anchor = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive && $0.keyWindow != nil })?
            .keyWindow else {
            throw GoogleOAuthError.browserUnavailable
        }
        self.scheme = scheme
        self.expectedState = expectedState
        self.anchor = anchor
    }

    func authorize(makeURL: @MainActor (String) -> URL) async throws -> GoogleAuthorizationGrant {
        let redirectURI = scheme + ":" + Self.callbackPath
        let url = makeURL(redirectURI)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                authorization = continuation
                let completion: ASWebAuthenticationSession.CompletionHandler = { [weak self] callback, error in
                    Task { @MainActor in self?.receive(callback, error: error, redirectURI: redirectURI) }
                }
                let session: ASWebAuthenticationSession
                if #available(iOS 17.4, *) {
                    session = ASWebAuthenticationSession(
                        url: url, callback: .customScheme(scheme), completionHandler: completion
                    )
                } else {
                    session = ASWebAuthenticationSession(
                        url: url, callbackURLScheme: scheme, completionHandler: completion
                    )
                }
                session.presentationContextProvider = self
                self.session = session
                guard session.start() else {
                    finish(.failure(GoogleOAuthError.browserUnavailable))
                    return
                }
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(300)) } catch { return }
                    self?.cancel(with: GoogleOAuthError.callbackTimeout)
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.cancel(with: CancellationError()) }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor
    }

    private func receive(_ callback: URL?, error: Error?, redirectURI: String) {
        if let error {
            if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                finish(.failure(CancellationError()))
            } else {
                finish(.failure(GoogleOAuthError.callbackUnavailable))
            }
            return
        }

        guard let callback, let components = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              components.scheme?.caseInsensitiveCompare(scheme) == .orderedSame,
              components.host == nil, components.port == nil, components.user == nil, components.password == nil,
              components.percentEncodedPath == Self.callbackPath, components.fragment == nil,
              let query = components.queryItems,
              query.filter({ $0.name == "state" }).map(\.value) == [expectedState] else {
            finish(.failure(GoogleOAuthError.invalidCallback))
            return
        }

        let errors = query.filter { $0.name == "error" }
        let codes = query.filter { $0.name == "code" }
        if errors.count == 1, codes.isEmpty, let error = errors[0].value {
            finish(.failure(error == "access_denied" ? GoogleOAuthError.accessDenied : GoogleOAuthError.authorizationFailed))
        } else if errors.isEmpty, codes.count == 1, let code = codes[0].value, !code.isEmpty {
            finish(.success(GoogleAuthorizationGrant(code: code, redirectURI: redirectURI)))
        } else {
            finish(.failure(GoogleOAuthError.invalidCallback))
        }
    }

    private func cancel(with error: Error) {
        let activeSession = session
        finish(.failure(error))
        activeSession?.cancel()
    }

    private func finish(_ result: Result<GoogleAuthorizationGrant, Error>) {
        guard let continuation = authorization else { return }
        authorization = nil
        timeout?.cancel()
        timeout = nil
        session = nil
        continuation.resume(with: result)
    }
}
#else
@MainActor
private final class GoogleRedirectListener {

    private let listener: NWListener
    private let expectedState: String
    private var authorization: CheckedContinuation<GoogleAuthorizationGrant, Error>?
    private var redirectURI: String?
    private var timeout: Task<Void, Never>?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init(expectedState: String) throws {
        self.expectedState = expectedState
        let parameters = NWParameters.tcp
        // An ephemeral port bound to the IPv4 loopback address, never a wildcard listener.
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.requiredInterfaceType = .loopback
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw GoogleOAuthError.callbackUnavailable
        }
    }

    func authorize(makeURL: @escaping @MainActor (String) -> URL) async throws -> GoogleAuthorizationGrant {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                authorization = continuation
                listener.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor in self?.listenerChanged(state, makeURL: makeURL) }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    Task { @MainActor in
                        guard let self else { connection.cancel(); return }
                        self.accept(connection)
                    }
                }
                listener.start(queue: .main)
                timeout = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 300_000_000_000) } catch { return }
                    self?.finish(.failure(GoogleOAuthError.callbackTimeout))
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.finish(.failure(CancellationError())) }
        }
    }

    private func listenerChanged(_ state: NWListener.State, makeURL: @MainActor (String) -> URL) {
        guard authorization != nil else { return }
        switch state {
        case .ready:
            guard redirectURI == nil else { return }
            guard let port = listener.port, port.rawValue != 0 else {
                finish(.failure(GoogleOAuthError.callbackUnavailable))
                return
            }
            let uri = "http://127.0.0.1:\(port.rawValue)"
            redirectURI = uri
            if !NSWorkspace.shared.open(makeURL(uri)) { finish(.failure(GoogleOAuthError.browserUnavailable)) }
        case .failed, .cancelled:
            finish(.failure(GoogleOAuthError.callbackUnavailable))
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        guard authorization != nil, connections.count < 8 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.start(queue: .main)
        receive(connection, data: Data())
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak connection] in
            guard let connection else { return }
            self?.connections.removeValue(forKey: id)
            connection.cancel()
        }
    }

    private func receive(_ connection: NWConnection, data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { [weak self, weak connection] chunk, _, complete, error in
            Task { @MainActor in
                guard let self, let connection, self.connections[ObjectIdentifier(connection)] != nil else { return }
                var request = data
                request.append(chunk ?? Data())
                if request.count > 16_384 {
                    self.reply(connection, status: "431 Request Header Fields Too Large", message: "The request was too large.")
                } else if let end = request.range(of: Data("\r\n\r\n".utf8)) {
                    self.handle(Data(request[..<end.lowerBound]), connection: connection)
                } else if complete || error != nil {
                    self.connections.removeValue(forKey: ObjectIdentifier(connection))
                    connection.cancel()
                } else {
                    self.receive(connection, data: request)
                }
            }
        }
    }

    private func handle(_ request: Data, connection: NWConnection) {
        guard let redirectURI,
              let text = String(data: request, encoding: .utf8),
              let line = text.components(separatedBy: "\r\n").first else {
            reply(connection, status: "400 Bad Request", message: "Invalid sign-in request.")
            return
        }
        let parts = line.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/"),
              let url = URLComponents(string: redirectURI + parts[1]),
              url.path == "/", url.fragment == nil,
              let query = url.queryItems,
              query.filter({ $0.name == "state" }).count == 1,
              query.first(where: { $0.name == "state" })?.value == expectedState else {
            reply(connection, status: "400 Bad Request", message: "This request did not match the sign-in in progress.")
            return
        }

        let errors = query.filter { $0.name == "error" }
        let codes = query.filter { $0.name == "code" }
        if errors.count == 1, codes.isEmpty, let error = errors[0].value {
            reply(connection, status: "200 OK", message: "Return to Open Inbox to see the sign-in result.")
            finish(.failure(error == "access_denied" ? GoogleOAuthError.accessDenied : GoogleOAuthError.authorizationFailed))
        } else if errors.isEmpty, codes.count == 1, let code = codes[0].value, !code.isEmpty {
            reply(connection, status: "200 OK", message: "Authorization received. Return to Open Inbox to finish connecting Gmail.")
            finish(.success(GoogleAuthorizationGrant(code: code, redirectURI: redirectURI)))
        } else {
            reply(connection, status: "400 Bad Request", message: "Invalid sign-in response.")
        }
    }

    private func reply(_ connection: NWConnection, status: String, message: String) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        let body = Data(message.utf8)
        let headers = [
            "HTTP/1.1 \(status)",
            "Content-Type: text/plain; charset=utf-8",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "Referrer-Policy: no-referrer",
            "X-Content-Type-Options: nosniff",
            "Connection: close",
            "", "",
        ]
        connection.send(content: Data(headers.joined(separator: "\r\n").utf8) + body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func finish(_ result: Result<GoogleAuthorizationGrant, Error>) {
        guard let continuation = authorization else { return }
        authorization = nil
        timeout?.cancel()
        listener.cancel()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        continuation.resume(with: result)
    }
}
#endif

private enum GoogleOAuthError: LocalizedError {
    case sampleOnly
    case invalidConfiguration, signInInProgress, randomFailure, callbackUnavailable, callbackTimeout
#if os(iOS)
    case accountClientUnavailable, invalidCallback
#endif
    case browserUnavailable, accessDenied, authorizationFailed, missingRefreshToken, accountUnavailable
    case reconnect, scopeUpgradeRequired, accountMismatch, clientRejected, unexpectedScope, googleResponse(Int), invalidGoogleResponse
    case connectionFailed, networkTimeout, gmailUnavailable, invalidKeychainRecord, keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .sampleOnly:
            "Sample-only mode is active. Reopen Open Inbox normally to connect Gmail."
        case .invalidConfiguration:
            "Choose a Google Cloud OAuth client JSON file for the Desktop app application type."
#if os(iOS)
        case .accountClientUnavailable:
            "This build has no Google sign-in configuration for this account. Add its iOS client ID and URL scheme in Xcode, then reinstall Open Inbox."
        case .invalidCallback:
            "Google returned a sign-in response that didn’t match the request. Try again from Open Inbox."
#endif
        case .signInInProgress:
            "A Google sign-in is already in progress. Finish it in your browser and try again."
        case .randomFailure:
#if os(iOS)
            "iOS could not start a secure sign-in. Try again."
#else
            "macOS could not start a secure sign-in. Try again."
#endif
        case .callbackUnavailable:
#if os(iOS)
            "Open Inbox could not receive the Google sign-in response on this iPhone. Try again."
#else
            "Open Inbox could not receive the sign-in response on this Mac. Try again."
#endif
        case .callbackTimeout:
            "Google sign-in expired after five minutes. Try again from Open Inbox."
        case .browserUnavailable:
#if os(iOS)
            "Open Inbox could not open Google sign-in. Return to the app and try again."
#else
            "Open Inbox could not open your default browser for Google sign-in."
#endif
        case .accessDenied:
            "Gmail access was declined. You can try again whenever you’re ready."
        case .authorizationFailed:
            "Google could not authorize sign-in. Check the browser message and your Google Cloud settings."
        case .missingRefreshToken:
            "Google did not issue permission to stay signed in. Try adding the account again and allow Gmail access."
        case .accountUnavailable:
            "This Gmail account is no longer connected."
        case .reconnect:
            "Google rejected this sign-in or the previous access expired. Reconnect the account to continue."
        case .scopeUpgradeRequired:
            "Reconnect this Gmail account to allow Open Inbox to create and change Gmail labels."
        case .accountMismatch:
#if os(iOS)
            "Google returned a different Gmail account. Try again and choose the account shown in Open Inbox."
#else
            "Google returned a different Gmail account. Reconnect and choose the original account."
#endif
        case .clientRejected:
#if os(iOS)
            "Google rejected the iOS OAuth client. Check the client ID and app bundle identifier in Google Cloud."
#else
            "Google rejected the desktop OAuth client. Download a current JSON file for the client and try again."
#endif
        case .unexpectedScope:
            "Open Inbox could not get permission to change Gmail labels. Reconnect and grant the requested Gmail permission."
        case .googleResponse(let status):
            "Google could not complete the request (HTTP \(status)). Try again."
        case .invalidGoogleResponse:
            "Google returned an incomplete sign-in response. Try again."
        case .connectionFailed:
            "Open Inbox could not reach Google. Check your internet connection and try again."
        case .networkTimeout:
            "Google did not respond in time. Try again."
        case .gmailUnavailable:
            "Google blocked the Gmail profile request. Check that the Gmail API is enabled and your account can authorize this client."
        case .invalidKeychainRecord:
            "Open Inbox could not read one or more stored Gmail accounts from Keychain."
        case .keychain(let status):
#if os(iOS)
            "Open Inbox could not access iPhone Keychain (error \(status)). Unlock your iPhone and try again."
#else
            "Open Inbox could not access macOS Keychain (error \(status)). Unlock your login keychain if needed, then try again and allow the macOS prompt."
#endif
        }
    }
}
