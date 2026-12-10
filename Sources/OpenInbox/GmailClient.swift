import CoreFoundation
import Foundation

struct GmailClient: Sendable {
    private static let baseURL = URL(string: "https://gmail.googleapis.com/gmail/v1/users/me")!
    private static let privateSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private let accessToken: String
    private let session: URLSession

    init(accessToken: String, session: URLSession? = nil) {
        self.accessToken = accessToken
        self.session = session ?? Self.privateSession
    }

    func profile() async throws -> GmailProfile {
        try await request(Self.baseURL.appendingPathComponent("profile"))
    }

    func history(startingAt id: String) async throws -> GmailInboxHistory {
        let url = Self.baseURL.appendingPathComponent("history")
        var messageIDs: Set<String> = []
        var latestHistoryID = id
        var pageToken: String?
        var visitedTokens: Set<String> = []
        repeat {
            try Task.checkCancellation()
            var query = [
                URLQueryItem(name: "startHistoryId", value: id),
                URLQueryItem(name: "historyTypes", value: "messageAdded"),
                URLQueryItem(name: "labelId", value: "INBOX"),
                URLQueryItem(name: "maxResults", value: "500")
            ]
            if let pageToken {
                guard visitedTokens.insert(pageToken).inserted else { throw GmailClientError.invalidResponse }
                query.append(URLQueryItem(name: "pageToken", value: pageToken))
            }

            let page: HistoryPage
            do {
                page = try await request(url, query: query)
            } catch GmailClientError.server(404) {
                throw GmailClientError.historyExpired
            }
            guard !page.historyId.isEmpty else { throw GmailClientError.invalidResponse }
            for record in page.history ?? [] {
                for addition in record.messagesAdded ?? [] {
                    messageIDs.insert(addition.message.id)
                }
            }
            latestHistoryID = page.historyId
            pageToken = page.nextPageToken
        } while pageToken != nil
        return GmailInboxHistory(newMessageIDs: messageIDs, latestHistoryID: latestHistoryID)
    }

    func labels() async throws -> [GmailLabel] {
        let response: LabelsResponse = try await request(Self.baseURL.appendingPathComponent("labels"))
        return response.labels ?? []
    }

    func label(id: String) async throws -> GmailLabel {
        try await request(Self.baseURL.appendingPathComponent("labels").appendingPathComponent(id))
    }

    func createLabel(name: String) async throws -> GmailLabel {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw GmailClientError.invalidLabelName }

        let body = try JSONEncoder().encode(LabelSettings(name: name))
        do {
            return try await request(Self.baseURL.appendingPathComponent("labels"), method: .post, body: body)
        } catch GmailClientError.server(409) {
            throw GmailClientError.labelAlreadyExists
        } catch GmailClientError.server(400) {
            throw GmailClientError.invalidLabelName
        }
    }

    func editLabel(
        id: String, name: String? = nil, textColor: String? = nil, backgroundColor: String? = nil,
        sidebarVisibility: String? = nil, messageVisibility: String? = nil
    ) async throws -> GmailLabel {
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name?.isEmpty != true else { throw GmailClientError.invalidLabelName }
        if let sidebarVisibility, !["labelShow", "labelShowIfUnread", "labelHide"].contains(sidebarVisibility) {
            throw GmailClientError.invalidLabelVisibility
        }
        if let messageVisibility, !["show", "hide"].contains(messageVisibility) {
            throw GmailClientError.invalidLabelVisibility
        }

        let color: LabelSettings.Color?
        if textColor != nil || backgroundColor != nil {
            guard let textColor = textColor?.lowercased(), let backgroundColor = backgroundColor?.lowercased(),
                  GmailLabel.Color.palette.contains(textColor), GmailLabel.Color.palette.contains(backgroundColor) else {
                throw GmailClientError.invalidLabelColor
            }
            color = LabelSettings.Color(textColor: textColor, backgroundColor: backgroundColor)
        } else {
            color = nil
        }

        let changes = LabelSettings(
            name: name, color: color, labelListVisibility: sidebarVisibility, messageListVisibility: messageVisibility
        )
        let body = try JSONEncoder().encode(changes)
        let url = Self.baseURL.appendingPathComponent("labels").appendingPathComponent(id)
        do {
            return try await request(url, method: .patch, body: body)
        } catch GmailClientError.server(409) {
            throw GmailClientError.labelAlreadyExists
        } catch GmailClientError.server(404) {
            throw GmailClientError.labelNotFound
        } catch GmailClientError.server(400) {
            throw GmailClientError.invalidLabelSettings
        }
    }

    func deleteLabel(id: String) async throws {
        let url = Self.baseURL.appendingPathComponent("labels").appendingPathComponent(id)
        do {
            _ = try await send(url, method: .delete)
        } catch GmailClientError.server(404) {
            throw GmailClientError.labelNotFound
        }
    }

    func threads(labelIDs: [String], query: String, pageToken: String? = nil) async throws -> GmailThreadPage {
        var items = [URLQueryItem(name: "maxResults", value: "24")]
        items += labelIDs.map { URLQueryItem(name: "labelIds", value: $0) }
        if labelIDs.contains("SPAM") || labelIDs.contains("TRASH") {
            items.append(URLQueryItem(name: "includeSpamTrash", value: "true"))
        }
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "q", value: query))
        }
        if let pageToken {
            items.append(URLQueryItem(name: "pageToken", value: pageToken))
        }
        return try await request(Self.baseURL.appendingPathComponent("threads"), query: items)
    }

    func thread(id: String, format: GmailThreadFormat = .full) async throws -> GmailThread {
        let url = threadURL(id: id)
        var items = [URLQueryItem(name: "format", value: format == .metadata ? "metadata" : "full")]
        switch format {
        case .full:
            break
        case .metadata:
            items += ["From", "Subject", "To", "Cc", "Date"].map { URLQueryItem(name: "metadataHeaders", value: $0) }
        case .preview:
            items.append(URLQueryItem(
                name: "fields", value: "id,messages(id,labelIds,snippet,internalDate,payload(headers))"
            ))
        }
        return try await request(url, query: items)
    }

    func updateLabels(threadID: String, add: [String], remove: [String]) async throws -> GmailThread {
        guard !add.isEmpty || !remove.isEmpty else { return try await thread(id: threadID, format: .metadata) }
        guard add.count <= 100, remove.count <= 100, Set(add).isDisjoint(with: remove) else {
            throw GmailClientError.invalidLabelUpdate
        }

        let url = threadURL(id: threadID).appendingPathComponent("modify")
        let body = try JSONEncoder().encode(LabelUpdate(addLabelIds: add, removeLabelIds: remove))
        return try await request(url, method: .post, body: body)
    }

    func trashThread(id: String) async throws -> GmailThread {
        try await request(threadURL(id: id).appendingPathComponent("trash"), method: .post)
    }

    func restoreThread(id: String) async throws -> GmailThread {
        try await request(threadURL(id: id).appendingPathComponent("untrash"), method: .post)
    }

    func findDraftID(messageID: String) async throws -> String? {
        let url = Self.baseURL.appendingPathComponent("drafts")
        var pageToken: String?
        var visitedTokens: Set<String> = []
        repeat {
            var query = [URLQueryItem(name: "maxResults", value: "100")]
            if let pageToken {
                guard visitedTokens.insert(pageToken).inserted else { throw GmailClientError.invalidResponse }
                query.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            let page: DraftPage = try await request(url, query: query)
            if let draft = page.drafts?.first(where: { $0.message?.id == messageID }) {
                return draft.id
            }
            pageToken = page.nextPageToken
        } while pageToken != nil
        return nil
    }

    func downloadAttachment(_ attachment: GmailAttachment) async throws -> Data {
        if let data = attachment.inlineData { return data }
        guard let attachmentID = attachment.serverAttachmentID else { throw GmailClientError.attachmentUnavailable }
        let body = try await attachmentBody(messageID: attachment.messageID, attachmentID: attachmentID)
        guard let data = body.bytes else { throw GmailClientError.invalidResponse }
        return data
    }

    func downloadHTML(_ part: GmailHTMLPart) async throws -> String {
        let maxBytes = 2 * 1_024 * 1_024
        guard (part.size ?? 0) <= maxBytes else { throw GmailClientError.htmlBodyTooLarge }

        let body = try await attachmentBody(messageID: part.messageID, attachmentID: part.attachmentID)
        guard (body.size ?? 0) <= maxBytes, (body.data?.utf8.count ?? 0) <= ((maxBytes + 2) / 3) * 4 else {
            throw GmailClientError.htmlBodyTooLarge
        }
        guard let bytes = body.bytes else { throw GmailClientError.invalidResponse }
        guard bytes.count <= maxBytes else { throw GmailClientError.htmlBodyTooLarge }
        guard let html = EmailText.decodeText(bytes, contentType: part.contentType),
              !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GmailClientError.invalidResponse
        }
        return html
    }

    private func attachmentBody(messageID: String, attachmentID: String) async throws -> MessagePart.Body {
        let url = Self.baseURL.appendingPathComponent("messages").appendingPathComponent(messageID)
            .appendingPathComponent("attachments").appendingPathComponent(attachmentID)
        do {
            return try await request(url)
        } catch GmailClientError.server(404) {
            throw GmailClientError.attachmentUnavailable
        }
    }

    private func threadURL(id: String) -> URL {
        Self.baseURL.appendingPathComponent("threads").appendingPathComponent(id)
    }

    private func request<Response: Decodable>(
        _ endpoint: URL, method: Method = .get, query: [URLQueryItem] = [], body: Data? = nil
    ) async throws -> Response {
        let data = try await send(endpoint, method: method, query: query, body: body)
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw GmailClientError.invalidResponse
        }
    }

    private func send(
        _ endpoint: URL, method: Method, query: [URLQueryItem] = [], body: Data? = nil
    ) async throws -> Data {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw GmailClientError.invalidResponse
        }
        if !query.isEmpty {
            components.queryItems = query
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw GmailClientError.invalidResponse }

        var request = URLRequest(url: url)
        request.httpMethod = method.rawValue
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            throw GmailClientError.connection
        }

        guard let httpResponse = response as? HTTPURLResponse else { throw GmailClientError.invalidResponse }
        switch httpResponse.statusCode {
        case 200..<300:
            return data
        case 401:
            throw GmailClientError.unauthorized
        case 403:
            throw GmailClientError.accessDenied
        case 429:
            throw GmailClientError.rateLimited
        default:
            throw GmailClientError.server(httpResponse.statusCode)
        }
    }

    private enum Method: String {
        case get = "GET"
        case post = "POST"
        case patch = "PATCH"
        case delete = "DELETE"
    }

    private struct LabelsResponse: Decodable {
        let labels: [GmailLabel]?
    }

    private struct DraftPage: Decodable {
        struct Draft: Decodable {
            struct MessageID: Decodable { let id: String }

            let id: String
            let message: MessageID?
        }

        let drafts: [Draft]?
        let nextPageToken: String?
    }

    private struct HistoryPage: Decodable {
        struct Record: Decodable {
            struct Addition: Decodable {
                struct Message: Decodable { let id: String }

                let message: Message
            }

            let messagesAdded: [Addition]?
        }

        let history: [Record]?
        let nextPageToken: String?
        let historyId: String
    }

    private struct LabelSettings: Encodable {
        struct Color: Encodable {
            let textColor: String
            let backgroundColor: String
        }

        var name: String? = nil
        var color: Color? = nil
        var labelListVisibility: String? = nil
        var messageListVisibility: String? = nil
    }

    private struct LabelUpdate: Encodable {
        let addLabelIds: [String]
        let removeLabelIds: [String]
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}

enum GmailThreadFormat: Sendable {
    case full, metadata, preview
}

enum GmailClientError: LocalizedError {
    case unauthorized
    case accessDenied
    case rateLimited
    case connection
    case invalidResponse
    case invalidLabelName
    case labelAlreadyExists
    case invalidLabelUpdate
    case invalidLabelVisibility
    case invalidLabelColor
    case invalidLabelSettings
    case labelNotFound
    case attachmentUnavailable
    case historyExpired
    case htmlBodyTooLarge
    case server(Int)

    var errorDescription: String? {
        switch self {
        case .unauthorized:
            return "Google needs you to sign in again."
        case .accessDenied:
            return "Google denied access to Gmail. Check that the Gmail API is enabled and the account has granted access."
        case .rateLimited:
            return "Gmail is limiting requests. Try again in a moment."
        case .connection:
            return "Could not reach Gmail. Check your connection and try again."
        case .invalidResponse:
            return "Gmail returned a response Open Inbox could not read."
        case .invalidLabelName:
            return "Choose a different label name. Gmail reserves names such as Inbox and Sent."
        case .labelAlreadyExists:
            return "A Gmail label with that name already exists."
        case .invalidLabelUpdate:
            return "Gmail can add or remove up to 100 labels per update. Each label can be changed once per update."
        case .invalidLabelVisibility:
            return "Choose one of Gmail’s supported label visibility settings."
        case .invalidLabelColor:
            return "Choose both a text color and a background color from Gmail’s palette."
        case .invalidLabelSettings:
            return "Gmail rejected these label settings. Check the name, color, or visibility and try again."
        case .labelNotFound:
            return "This label is no longer available in Gmail. Refresh the label list and try again."
        case .attachmentUnavailable:
            return "This attachment is no longer available from Gmail."
        case .historyExpired:
            return "Gmail’s saved mailbox history is no longer available."
        case .htmlBodyTooLarge:
            return "This HTML message exceeds the 2 MB display limit."
        case .server(let status):
            return "Gmail returned an error (HTTP \(status))."
        }
    }
}

struct GmailProfile: Decodable, Sendable {
    let emailAddress: String
    let historyID: String?

    private enum CodingKeys: String, CodingKey {
        case emailAddress
        case historyID = "historyId"
    }
}

struct GmailInboxHistory: Sendable {
    let newMessageIDs: Set<String>
    let latestHistoryID: String
}

struct GmailLabelStyle {
    let textColor: String?
    let backgroundColor: String?
    let sidebarVisibility: String?
    let messageVisibility: String?
}

struct GmailLabel: Decodable, Identifiable, Hashable, Sendable {
    struct Color: Decodable, Hashable, Sendable {
        let textColor: String?
        let backgroundColor: String?

        // Gmail accepts the same predefined palette for foreground and background colors.
        static let palette = [
            "#000000", "#434343", "#666666", "#999999", "#cccccc", "#efefef", "#f3f3f3", "#ffffff",
            "#fb4c2f", "#ffad47", "#fad165", "#16a766", "#43d692", "#4a86e8", "#a479e2", "#f691b3",
            "#f6c5be", "#ffe6c7", "#fef1d1", "#b9e4d0", "#c6f3de", "#c9daf8", "#e4d7f5", "#fcdee8",
            "#efa093", "#ffd6a2", "#fce8b3", "#89d3b2", "#a0eac9", "#a4c2f4", "#d0bcf1", "#fbc8d9",
            "#e66550", "#ffbc6b", "#fcda83", "#44b984", "#68dfa9", "#6d9eeb", "#b694e8", "#f7a7c0",
            "#cc3a21", "#eaa041", "#f2c960", "#149e60", "#3dc789", "#3c78d8", "#8e63ce", "#e07798",
            "#ac2b16", "#cf8933", "#d5ae49", "#0b804b", "#2a9c68", "#285bac", "#653e9b", "#b65775",
            "#822111", "#a46a21", "#aa8831", "#076239", "#1a764d", "#1c4587", "#41236d", "#83334c",
            "#464646", "#e7e7e7", "#0d3472", "#b6cff5", "#0d3b44", "#98d7e4", "#3d188e", "#e3d7ff",
            "#711a36", "#fbd3e0", "#8a1c0a", "#f2b2a8", "#7a2e0b", "#ffc8af", "#7a4706", "#ffdeb5",
            "#594c05", "#fbe983", "#684e07", "#fdedc1", "#0b4f30", "#b3efd3", "#04502e", "#a2dcc1",
            "#c2c2c2", "#4986e7", "#2da2bb", "#b99aff", "#994a64", "#f691b2", "#ff7537", "#ffad46",
            "#662e37", "#ebdbde", "#cca6ac", "#094228", "#42d692", "#16a765"
        ]
    }

    let id: String
    let name: String
    let type: String
    let color: Color?
    let labelListVisibility: String?
    let messageListVisibility: String?
    let messagesUnread: Int?
    let threadsUnread: Int?
}

struct GmailThreadPage: Decodable, Sendable {
    let threads: [GmailThreadReference]
    let nextPageToken: String?

    private enum CodingKeys: String, CodingKey { case threads, nextPageToken }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        threads = try container.decodeIfPresent([GmailThreadReference].self, forKey: .threads) ?? []
        nextPageToken = try container.decodeIfPresent(String.self, forKey: .nextPageToken)
    }
}

struct GmailThreadReference: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let snippet: String?

    private enum CodingKeys: String, CodingKey { case id, snippet }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        snippet = try container.decodeIfPresent(String.self, forKey: .snippet).map(EmailText.decodeEntities)
    }
}

struct GmailThread: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let messages: [GmailMessage]

    private enum CodingKeys: String, CodingKey { case id, messages }

    init(id: String, messages: [GmailMessage]) {
        self.id = id
        self.messages = messages.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            messages: try container.decode([GmailMessage].self, forKey: .messages)
        )
    }

    func latestMessage(preferDrafts: Bool = false) -> GmailMessage? {
        messages.last { $0.labelIDs.contains("DRAFT") == preferDrafts } ?? messages.last
    }
}

struct GmailAttachment: Identifiable, Hashable, Sendable {
    let id: String
    let partID: String?
    let messageID: String
    let filename: String
    let mimeType: String?
    let size: Int?
    let contentID: String?
    let isInline: Bool
    fileprivate let serverAttachmentID: String?
    fileprivate let inlineData: Data?

    var isDownloadable: Bool { serverAttachmentID != nil || inlineData != nil }
}

struct GmailHTMLPart: Identifiable, Hashable, Sendable {
    let size: Int?
    fileprivate let messageID: String
    fileprivate let attachmentID: String
    fileprivate let contentType: String?

    var id: String { "\(messageID):\(attachmentID)" }
}

struct GmailMessage: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    private(set) var labelIDs: [String]
    private(set) var hasLabelIDs: Bool
    let snippet: String?
    let date: Date?
    let subject: String?
    let from: String?
    let to: String?
    let cc: String?
    let bcc: String?
    let replyTo: String?
    let rfcMessageID: String?
    let inReplyTo: String?
    let references: [String]
    let plainText: String?
    let htmlBody: String?
    let remoteHTMLPart: GmailHTMLPart?
    let hasAttachment: Bool
    let attachments: [GmailAttachment]
    let isEditablePlainText: Bool

    private enum CodingKeys: String, CodingKey {
        case id, snippet, internalDate, payload
        case labelIDs = "labelIds"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        let decodedLabels = try container.decodeIfPresent([String].self, forKey: .labelIDs)
        labelIDs = decodedLabels ?? []
        hasLabelIDs = decodedLabels != nil
        snippet = try container.decodeIfPresent(String.self, forKey: .snippet).map(EmailText.decodeEntities)
        let payload = try container.decodeIfPresent(MessagePart.self, forKey: .payload)
        let internalDate = try container.decodeIfPresent(String.self, forKey: .internalDate)
        date = internalDate.flatMap(Int64.init).map { Date(timeIntervalSince1970: Double($0) / 1_000) }
            ?? payload?.header("Date").flatMap(EmailText.decodeDate)
        subject = payload?.header("Subject").map(EmailText.decodeHeader)
        from = payload?.header("From").map(EmailText.decodeHeader)
        to = payload?.header("To").map(EmailText.decodeHeader)
        cc = payload?.header("Cc").map(EmailText.decodeHeader)
        bcc = payload?.header("Bcc").map(EmailText.decodeHeader)
        replyTo = payload?.header("Reply-To").map(EmailText.decodeHeader)
        rfcMessageID = EmailText.messageIDs(in: payload?.header("Message-ID")).first
        inReplyTo = EmailText.messageIDs(in: payload?.header("In-Reply-To")).first
        references = EmailText.messageIDs(in: payload?.header("References"))
        let html = payload?.text(for: "text/html")
        htmlBody = html
        remoteHTMLPart = html == nil ? payload?.remoteHTMLPart(messageID: id) : nil
        plainText = payload?.text(for: "text/plain") ?? html.flatMap(EmailText.htmlToText)
        hasAttachment = payload?.hasAttachment ?? false
        attachments = payload?.attachments(messageID: id) ?? []
        isEditablePlainText = payload?.mimeType?.lowercased() == "text/plain" && !hasAttachment
    }

    func replacingLabelIDs(_ labels: [String]) -> GmailMessage {
        var updated = self
        updated.labelIDs = labels
        updated.hasLabelIDs = true
        return updated
    }
}

private struct MessagePart: Decodable {
    struct Header: Decodable {
        let name: String
        let value: String
    }

    struct Body: Decodable {
        let data: String?
        let attachmentId: String?
        let size: Int?

        var bytes: Data? {
            if let data { return EmailText.decodeBase64URL(data) }
            return size == 0 ? Data() : nil
        }
    }

    let partId: String?
    let mimeType: String?
    let filename: String?
    let headers: [Header]?
    let body: Body?
    let parts: [MessagePart]?

    func header(_ name: String) -> String? {
        headers?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    func text(for type: String) -> String? {
        guard !isAttachment else { return nil }
        if mimeType?.lowercased() == type,
           let encoded = body?.data,
           let data = EmailText.decodeBase64URL(encoded),
           let text = EmailText.decodeText(data, contentType: header("Content-Type")),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        for part in parts ?? [] {
            if let text = part.text(for: type) { return text }
        }
        return nil
    }

    func remoteHTMLPart(messageID: String) -> GmailHTMLPart? {
        guard !isAttachment else { return nil }
        if mimeType?.lowercased() == "text/html", let attachmentID = body?.attachmentId, !attachmentID.isEmpty {
            return GmailHTMLPart(
                size: body?.size, messageID: messageID, attachmentID: attachmentID,
                contentType: header("Content-Type")
            )
        }
        return parts?.lazy.compactMap { $0.remoteHTMLPart(messageID: messageID) }.first
    }

    private var isAttachment: Bool {
        if let filename, !filename.isEmpty { return true }
        return disposition == "attachment"
    }

    private var disposition: String? {
        header("Content-Disposition")?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var contentID: String? {
        let delimiters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>"))
        guard let id = header("Content-ID")?.trimmingCharacters(in: delimiters), !id.isEmpty,
              !id.contains(where: { $0.isWhitespace || $0 == "<" || $0 == ">" }) else { return nil }
        return id
    }

    var hasAttachment: Bool {
        isAttachment || (parts?.contains { $0.hasAttachment } ?? false)
    }

    func attachments(messageID: String, path: String = "0") -> [GmailAttachment] {
        let contentID = contentID
        let inline = disposition == "inline" || (disposition != "attachment" && contentID != nil)
        let generatedName = inline && contentID != nil ? Self.inlineImageNames[mimeType?.lowercased() ?? ""] : nil
        let namedFile = filename.flatMap { $0.isEmpty ? nil : $0 }
        if let filename = namedFile ?? generatedName {
            let serverID = body?.attachmentId.flatMap { $0.isEmpty ? nil : $0 }
            return [GmailAttachment(
                id: "\(messageID):\(path)", partID: partId, messageID: messageID, filename: filename,
                mimeType: mimeType, size: body?.size, contentID: contentID, isInline: inline,
                serverAttachmentID: serverID,
                inlineData: serverID == nil ? body?.bytes : nil
            )]
        }
        return (parts ?? []).enumerated().flatMap { index, part in
            part.attachments(messageID: messageID, path: "\(path).\(index)")
        }
    }

    private static let inlineImageNames = [
        "image/png": "inline.png", "image/jpeg": "inline.jpg",
        "image/gif": "inline.gif", "image/webp": "inline.webp"
    ]
}

private enum EmailText {
    private static let encodedWord = try! NSRegularExpression(pattern: #"=\?([^?\s]+)\?([bBqQ])\?([^?]*)\?="#)
    private static let entityPattern = try! NSRegularExpression(pattern: #"&(#(?:x|X)[0-9a-fA-F]+|#[0-9]+|[A-Za-z]+);"#)
    private static let messageIDPattern = try! NSRegularExpression(pattern: #"<[^<>@\s]+@[^<>@\s]+>"#)

    static func messageIDs(in header: String?) -> [String] {
        guard let header else { return [] }
        return messageIDPattern.matches(in: header, range: NSRange(header.startIndex..., in: header))
            .compactMap { Range($0.range, in: header).map { String(header[$0]) } }
    }

    static func decodeDate(_ header: String) -> Date? {
        let value = header
            .replacingOccurrences(of: #"\([^()]*\)"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .replacingOccurrences(of: #"^[A-Za-z]{3}\s*,\s*"#, with: "", options: .regularExpression)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm Z"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }

    static func decodeBase64URL(_ encoded: String) -> Data? {
        let standard = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = (4 - standard.count % 4) % 4
        return Data(base64Encoded: standard + String(repeating: "=", count: padding))
    }

    static func decodeText(_ data: Data, contentType: String?) -> String? {
        if let contentType,
           let match = contentType.range(of: #"charset\s*=\s*["']?[-\w.]+"#, options: [.regularExpression, .caseInsensitive]),
           let equals = contentType[match].firstIndex(of: "=") {
            let name = contentType[contentType.index(after: equals)..<match.upperBound]
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
            let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if encoding != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) {
                return text
            }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
    }

    static func decodeHeader(_ value: String) -> String {
        let unfolded = value.replacingOccurrences(of: #"\r?\n[ \t]+"#, with: " ", options: .regularExpression)
        let matches = encodedWord.matches(in: unfolded, range: NSRange(unfolded.startIndex..., in: unfolded))
        var result = ""
        var end = unfolded.startIndex
        var previousWasEncoded = false
        for match in matches {
            guard let range = Range(match.range, in: unfolded),
                  let charset = Range(match.range(at: 1), in: unfolded),
                  let encoding = Range(match.range(at: 2), in: unfolded),
                  let content = Range(match.range(at: 3), in: unfolded) else { continue }
            let gap = unfolded[end..<range.lowerBound]
            let data = unfolded[encoding].lowercased() == "b"
                ? decodeBase64URL(String(unfolded[content]))
                : decodeQuotedHeaderWord(unfolded[content])
            let word = data.flatMap { decodeText($0, contentType: "charset=\(unfolded[charset])") }
            if !previousWasEncoded || word == nil || !gap.allSatisfy(\.isWhitespace) {
                result.append(contentsOf: gap)
            }
            result += word ?? String(unfolded[range])
            previousWasEncoded = word != nil
            end = range.upperBound
        }
        result.append(contentsOf: unfolded[end...])
        return result
    }

    private static func decodeQuotedHeaderWord(_ word: Substring) -> Data? {
        var result = Data()
        var remaining = word.utf8[...]
        while let byte = remaining.popFirst() {
            switch byte {
            case 95: // RFC 2047 represents spaces with underscores.
                result.append(32)
            case 61:
                guard remaining.count >= 2,
                      let pair = String(bytes: remaining.prefix(2), encoding: .ascii),
                      let decoded = UInt8(pair, radix: 16) else { return nil }
                result.append(decoded)
                remaining = remaining.dropFirst(2)
            default:
                result.append(byte)
            }
        }
        return result
    }

    // Read HTML-only messages as text. A web view is unnecessary and no content is loaded from the network.
    static func htmlToText(_ html: String) -> String? {
        let text = html
            .replacingOccurrences(of: #"(?is)<!--.*?-->|<(head|style|script|template)\b[^>]*>.*?</\1\s*>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)<br\b[^>]*>|</(?:div|p|li|tr|h[1-6]|blockquote|section)\s*>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
        let result = decodeEntities(text)
            .replacingOccurrences(of: #"[\t ]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #" *\n *"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let matches = entityPattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            guard let range = Range(match.range(at: 1), in: text) else { continue }
            let entity = text[range]
            let replacement: String?
            if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                replacement = UInt32(entity.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map(String.init)
            } else if entity.hasPrefix("#") {
                replacement = UInt32(entity.dropFirst()).flatMap(Unicode.Scalar.init).map(String.init)
            } else {
                replacement = namedEntities[String(entity)]
            }
            if let replacement { result.replaceCharacters(in: match.range, with: replacement) }
        }
        return result as String
    }

    private static let namedEntities = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "hellip": "…", "mdash": "—", "ndash": "–", "lsquo": "‘", "rsquo": "’",
        "ldquo": "“", "rdquo": "”", "bull": "•", "copy": "©", "reg": "®"
    ]
}
