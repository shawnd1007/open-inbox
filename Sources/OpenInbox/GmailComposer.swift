import Foundation

struct GmailReplyReference: Sendable {
    let threadID: String
    let messageID: String
    let references: [String]

    init(threadID: String, messageID: String, references: [String] = []) {
        self.threadID = threadID
        self.messageID = messageID
        self.references = references
    }
}

struct GmailOutgoingMessage: Sendable {
    let from: String
    let to: [String]
    let cc: [String]
    let bcc: [String]
    let subject: String
    let body: String
    let reply: GmailReplyReference?

    init(
        from: String, to: [String], cc: [String] = [], bcc: [String] = [],
        subject: String, body: String, reply: GmailReplyReference? = nil
    ) {
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.reply = reply
    }
}

struct GmailComposer: Sendable {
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

    func saveDraft(_ message: GmailOutgoingMessage, draftID: String?) async throws -> String {
        let prepared = try MIMEMessage(message, sending: false)
        let drafts = Self.baseURL.appendingPathComponent("drafts")
        let url = try draftID.map { drafts.appendingPathComponent(try Self.gmailID($0)) } ?? drafts
        let data = try await submit(url, method: draftID == nil ? "POST" : "PUT", body: Draft(message: prepared))
        guard let draft = try? JSONDecoder().decode(DraftID.self, from: data),
              let id = try? Self.gmailID(draft.id) else {
            throw GmailClientError.invalidResponse
        }
        return id
    }

    func send(_ message: GmailOutgoingMessage) async throws {
        let prepared = try MIMEMessage(message, sending: true)
        let url = Self.baseURL.appendingPathComponent("messages").appendingPathComponent("send")
        try await sendMail(url, body: prepared)
    }

    func sendDraft(id: String) async throws {
        let draft = DraftID(id: try Self.gmailID(id))
        let url = Self.baseURL.appendingPathComponent("drafts").appendingPathComponent("send")
        try await sendMail(url, body: draft)
    }

    private func sendMail(_ url: URL, body: some Encodable) async throws {
        do {
            _ = try await submit(url, method: "POST", body: body)
        } catch GmailClientError.connection {
            throw GmailComposerError.deliveryUnconfirmed
        } catch GmailClientError.server(let status) where (500..<600).contains(status) {
            throw GmailComposerError.deliveryUnconfirmed
        }
    }

    private func submit(_ url: URL, method: String, body: some Encodable) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = method
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            throw GmailClientError.connection
        }
        guard let response = response as? HTTPURLResponse else { throw GmailClientError.invalidResponse }
        switch response.statusCode {
        case 200..<300: return data
        case 401: throw GmailClientError.unauthorized
        case 403: throw GmailClientError.accessDenied
        case 429: throw GmailClientError.rateLimited
        default: throw GmailClientError.server(response.statusCode)
        }
    }

    private static func gmailID(_ value: String) throws -> String {
        guard !value.isEmpty, value.utf8.count <= 256,
              value.range(of: #"[^A-Za-z0-9_-]"#, options: .regularExpression) == nil else {
            throw GmailComposerError.invalidIdentifier
        }
        return value
    }

    private struct Draft: Encodable { let message: MIMEMessage }
    private struct DraftID: Codable { let id: String }

    private struct MIMEMessage: Encodable {
        let raw: String
        let threadId: String?

        init(_ message: GmailOutgoingMessage, sending: Bool) throws {
            if sending && (message.to + message.cc + message.bcc).isEmpty {
                throw GmailComposerError.noRecipients
            }
            guard message.subject.unicodeScalars.allSatisfy({
                $0.value >= 32 && !(127...159).contains($0.value)
            }) else {
                throw GmailComposerError.invalidSubject
            }

            let calendar = DateFormatter()
            calendar.locale = Locale(identifier: "en_US_POSIX")
            calendar.calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)
            calendar.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
            var headers = [
                "From: \(try Self.mailbox(message.from))",
                "Date: \(calendar.string(from: Date()))",
                "Subject: \(Self.encodedSubject(message.subject))",
                "MIME-Version: 1.0",
                "Content-Type: text/plain; charset=UTF-8",
                "Content-Transfer-Encoding: base64",
            ]
            for (name, addresses) in [("To", message.to), ("Cc", message.cc), ("Bcc", message.bcc)] where !addresses.isEmpty {
                let fields = try addresses.map(Self.mailbox)
                headers.append("\(name): \(fields.joined(separator: ",\r\n "))")
            }

            if let reply = message.reply {
                threadId = try GmailComposer.gmailID(reply.threadID)
                let parentID = try Self.messageIdentifier(reply.messageID)
                var seen: Set<String> = [parentID]
                let previous = try reply.references.map(Self.messageIdentifier).filter { seen.insert($0).inserted }
                headers.append("In-Reply-To: \(parentID)")
                headers.append("References: \((previous + [parentID]).joined(separator: "\r\n "))")
            } else {
                threadId = nil
            }

            let body = message.body.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
            let encodedBody = Data(body.utf8).base64EncodedString(options: [
                .lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed,
            ])
            let mime = headers.joined(separator: "\r\n") + "\r\n\r\n" + encodedBody + "\r\n"
            raw = Data(mime.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }

        private static func mailbox(_ input: String) throws -> String {
            let address = input.trimmingCharacters(in: .whitespaces)
            let parts = address.split(separator: "@", omittingEmptySubsequences: false)
            let atom = #"[A-Za-z0-9!#$%&'*+/=?^_{}|~-]+"#
            let domainLabel = #"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?"#
            guard parts.count == 2, address.utf8.count <= 254, parts[0].utf8.count <= 64,
                  parts[0].range(of: "\\A\(atom)(?:\\.\(atom))*\\z", options: .regularExpression) != nil,
                  parts[1].range(of: "\\A\(domainLabel)(?:\\.\(domainLabel))+\\z", options: .regularExpression) != nil else {
                throw GmailComposerError.invalidAddress
            }
            return address
        }

        private static func messageIdentifier(_ input: String) throws -> String {
            let trimmed = input.trimmingCharacters(in: .whitespaces)
            let bare = trimmed.hasPrefix("<") && trimmed.hasSuffix(">") ? String(trimmed.dropFirst().dropLast()) : trimmed
            guard bare.utf8.count <= 900, bare.contains("@"), bare.utf8.allSatisfy({
                (33...126).contains($0) && $0 != 60 && $0 != 62
            }) else {
                throw GmailComposerError.invalidReply
            }
            return "<\(bare)>"
        }

        private static func encodedSubject(_ value: String) -> String {
            var words: [String] = []
            var bytes = Data()
            for scalar in value.unicodeScalars {
                let slice = Data(String(scalar).utf8)
                if bytes.count + slice.count > 42 {
                    words.append("=?UTF-8?B?\(bytes.base64EncodedString())?=")
                    bytes.removeAll(keepingCapacity: true)
                }
                bytes.append(slice)
            }
            if !bytes.isEmpty { words.append("=?UTF-8?B?\(bytes.base64EncodedString())?=") }
            return words.joined(separator: "\r\n ")
        }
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

private enum GmailComposerError: LocalizedError {
    case invalidAddress, invalidSubject, noRecipients, invalidReply, invalidIdentifier, deliveryUnconfirmed

    var errorDescription: String? {
        switch self {
        case .invalidAddress: "Enter a valid email address, such as name@example.com."
        case .invalidSubject: "Use a single line of text for the subject."
        case .noRecipients: "Add at least one recipient before sending."
        case .invalidReply: "Open Inbox could not match the reply to the original message."
        case .invalidIdentifier: "Open Inbox could not identify this draft or conversation."
        case .deliveryUnconfirmed: "Gmail did not confirm delivery. Check Sent before trying again."
        }
    }
}
