import SwiftUI

struct ReaderMessage: Identifiable {
    let id: String
    let sender: String
    let address: String?
    let recipient: String?
    let cc: String?
    let date: Date?
    let snippet: String?
    let isOutgoing: Bool
    let body: String?
    let html: String?
    let remoteHTMLPart: GmailHTMLPart?
    let hasAttachment: Bool
    let attachments: [GmailAttachment]

    init(_ row: MailMessage, hasAttachment: Bool) {
        id = row.id
        sender = row.sender
        address = row.address
        recipient = nil
        cc = nil
        date = row.date
        snippet = nil
        isOutgoing = row.isOutgoing
        body = row.body
        html = nil
        remoteHTMLPart = nil
        self.hasAttachment = hasAttachment
        attachments = []
    }

    init(_ row: GmailMessage) {
        id = row.id
        sender = displayName(row.from ?? "Unknown sender")
        address = row.from
        recipient = row.to
        cc = row.cc
        date = row.date
        snippet = row.snippet
        isOutgoing = row.labelIDs.contains("SENT")
        body = row.plainText
        html = row.htmlBody
        remoteHTMLPart = row.remoteHTMLPart
        hasAttachment = row.hasAttachment
        attachments = row.attachments
    }

    var preview: String? {
        let text = (snippet ?? body ?? "").prefix(240)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.isEmpty ? nil : text
    }

    var senderEmail: String? {
        guard let address else { return nil }
        let email: Substring
        if let opening = address.lastIndex(of: "<"),
           let closing = address[opening...].firstIndex(of: ">") {
            email = address[address.index(after: opening)..<closing]
        } else {
            email = address[...]
        }
        let value = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.contains("@") ? value : nil
    }

    var files: [GmailAttachment] {
        let embedded = MailHTML.embeddedContentIDs(html)
        return attachments.filter { attachment in
            guard attachment.isInline, let contentID = attachment.contentID else { return true }
            return remoteHTMLPart == nil && !embedded.contains(contentID)
        }
    }
}

struct MessageBodyView: View {
    let message: ReaderMessage
    let fetchInline: ((GmailAttachment) async throws -> Data)?
    let fetchHTML: ((GmailHTMLPart) async throws -> String)?
    var earlierSenders: [String] = []

    @State private var remoteLoad: RemoteLoad?
    @State private var retryCount = 0
    @State private var resolvedHTML: ResolvedHTML?
    @State private var allowRemoteImages = false

    var body: some View {
        content.task(id: LoadKey(partID: message.remoteHTMLPart?.id, retryCount: retryCount)) {
            guard message.html == nil, let part = message.remoteHTMLPart, let fetchHTML else { return }
            remoteLoad = RemoteLoad(partID: part.id, status: .loading)
            do {
                let html = try await fetchHTML(part)
                try Task.checkCancellation()
                remoteLoad = RemoteLoad(partID: part.id, status: .loaded(html))
            } catch {
                guard !Task.isCancelled else { return }
                remoteLoad = RemoteLoad(partID: part.id, status: .failed(error.localizedDescription))
            }
        }
    }

    private var remoteStatus: RemoteLoad.Status? {
        guard message.html == nil, let part = message.remoteHTMLPart, fetchHTML != nil else { return nil }
        return remoteLoad?.partID == part.id ? remoteLoad?.status : .loading
    }

    private var downloadedHTML: String? {
        guard case .loaded(let html) = remoteStatus else { return nil }
        return html
    }

    @ViewBuilder
    private var content: some View {
        if let html = message.html ?? downloadedHTML {
            VStack(alignment: .leading, spacing: 8) {
                if !allowRemoteImages && MailHTML.hasExternalImages(html) {
                    Button {
                        allowRemoteImages = true
                    } label: {
                        Label("Load Images", systemImage: "photo")
                    }
                    .controlSize(.small)
                    .help("Load this message’s external images")
                }
                HTMLMessageView(
                    html: resolvedHTML?.source == html ? resolvedHTML?.result ?? html : html,
                    allowRemoteImages: allowRemoteImages, fallbackText: message.body, earlierSenders: earlierSenders
                )
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .task(id: html) {
                guard let fetchInline else { return }
                let result = await MailHTML.embedImages(in: html, from: message.attachments, fetch: fetchInline)
                if !Task.isCancelled { resolvedHTML = result.map { ResolvedHTML(source: html, result: $0) } }
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if let text = message.body, !text.isEmpty {
                    PlainMessageBody(text: text)
                } else if remoteStatus == nil {
                    Text("No readable text in this message.")
                        .foregroundStyle(.secondary)
                }

                switch remoteStatus {
                case .loading:
                    ProgressView("Loading formatted message…")
                        .controlSize(.small)
                case .failed(let reason):
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Couldn’t load the formatted message. \(reason)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("Retry") { retryCount += 1 }
                            .controlSize(.small)
                            .accessibilityLabel("Retry loading the formatted message")
                    }
                case .loaded, nil:
                    EmptyView()
                }
            }
        }
    }

    private struct LoadKey: Equatable {
        let partID: String?
        let retryCount: Int
    }

    private struct RemoteLoad {
        enum Status {
            case loading
            case loaded(String)
            case failed(String)
        }

        let partID: String
        let status: Status
    }

    private struct ResolvedHTML {
        let source: String
        let result: String
    }
}

struct PlainMessageBody: View {
    let text: String
    @State private var showsQuote = false

    var body: some View {
        let parts = PlainMessageParts(text: text)
        VStack(alignment: .leading, spacing: 10) {
            textBlock(parts.message)
            if let quote = parts.quote {
                DisclosureGroup(showsQuote ? "Hide Quoted Text" : "Show Quoted Text", isExpanded: $showsQuote) {
                    textBlock(quote)
                        .padding(.top, 6)
                }
                .font(.callout)
            }
        }
    }

    private func textBlock(_ text: String) -> some View {
        Text(MailHTML.linkified(text))
            .font(.body)
            .lineSpacing(4)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.openURL, OpenURLAction { url in
                MailHTML.isUserLink(url) ? .systemAction : .discarded
            })
    }
}

private struct PlainMessageParts {
    let message: String
    let quote: String?

    init(text: String) {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        let trimmed = lines.map { $0.trimmingCharacters(in: .whitespaces) }

        let boundary = [Self.replyAttribution(in: trimmed), Self.forwardedHeaders(in: trimmed)]
            .compactMap { $0 }
            .filter { index in trimmed[..<index].contains { !$0.isEmpty && !$0.hasPrefix(">") } }
            .min()
        if let boundary {
            message = lines[..<boundary].joined(separator: "\n").trimmingCharacters(in: .newlines)
            quote = lines[boundary...].joined(separator: "\n").trimmingCharacters(in: .newlines)
        } else {
            message = text
            quote = nil
        }
    }

    private static func replyAttribution(in lines: [String]) -> Int? {
        guard let last = lines.lastIndex(where: { !$0.isEmpty }), lines[last].hasPrefix(">"),
              let end = lines[..<last].lastIndex(where: { !$0.isEmpty && !$0.hasPrefix(">") }),
              lines[end].lowercased().hasSuffix("wrote:") else { return nil }

        for start in (max(0, end - 2)...end).reversed() {
            let candidate = lines[start...end]
            guard !candidate.contains(where: { $0.isEmpty || $0.hasPrefix(">") }) else { break }
            let attribution = candidate.joined(separator: " ").lowercased()
            if attribution.hasPrefix("on "), attribution.hasSuffix(" wrote:"),
               attribution.contains(where: \.isNumber) || attribution.contains("@") { return start }
        }
        return nil
    }

    private static func forwardedHeaders(in lines: [String]) -> Int? {
        let separators = ["-----Original Message-----", "---------- Forwarded message ---------", "Begin forwarded message:"]
        for boundary in lines.indices where separators.contains(lines[boundary]) {
            let remainder = lines.dropFirst(boundary + 1).drop(while: \.isEmpty)
            let headers = remainder.prefix { !$0.isEmpty }
            let original = remainder.dropFirst(headers.count).drop(while: \.isEmpty)
            guard headers.count >= 3, headers.count <= 16, !original.isEmpty else { continue }
            if let quoted = original.firstIndex(where: { $0.hasPrefix(">") }),
               original[quoted...].contains(where: { !$0.isEmpty && !$0.hasPrefix(">") }) { continue }
            let names = Set(headers.compactMap { header -> String? in
                guard let colon = header.firstIndex(of: ":") else { return nil }
                return header[..<colon].lowercased()
            })
            if names.contains("from"), names.contains("subject"),
               !names.isDisjoint(with: ["to", "date", "sent"]) { return boundary }
        }
        return nil
    }
}

enum MailHTML {
    private static let contentReference = try? NSRegularExpression(
        pattern: #"cid:([^\s"'<>),]+)"#, options: .caseInsensitive
    )
    private static let externalImage = try? NSRegularExpression(
        pattern: #"(?:<(?:img|source)\b[^>]*\b(?:src|srcset)\s*=\s*|url\(\s*|\bbackground\s*=\s*)["']?(?:https://|//)"#,
        options: .caseInsensitive
    )
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let imageMIMETypes: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp"]

    static func hasExternalImages(_ html: String) -> Bool {
        externalImage?.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)) != nil
    }

    static func embeddedContentIDs(_ html: String?) -> Set<String> {
        guard let html else { return [] }
        return Set(references(in: html).map(\.id))
    }

    static func embedImages(
        in html: String, from attachments: [GmailAttachment],
        fetch: (GmailAttachment) async throws -> Data
    ) async -> String? {
        let references = references(in: html)
        guard !references.isEmpty else { return nil }
        let needed = Set(references.map(\.id))
        let maxImageSize = 1_500_000
        var replacements: [String: String] = [:]

        let candidates = attachments.filter { attachment in
            guard let id = attachment.contentID, let mime = attachment.mimeType?.lowercased() else { return false }
            return attachment.isInline && needed.contains(id) && imageMIMETypes.contains(mime) &&
                attachment.isDownloadable && (attachment.size ?? 0) <= maxImageSize
        }
        for attachment in candidates.prefix(8) {
            guard !Task.isCancelled else { return nil }
            guard let id = attachment.contentID, let mime = attachment.mimeType?.lowercased(),
                  replacements[id] == nil,
                  let bytes = try? await fetch(attachment),
                  !bytes.isEmpty, bytes.count <= maxImageSize else { continue }
            replacements[id] = "data:\(mime);base64,\(bytes.base64EncodedString())"
        }
        guard !replacements.isEmpty else { return nil }

        var output = html
        for reference in references.reversed() {
            if let replacement = replacements[reference.id], let range = Range(reference.range, in: output) {
                output.replaceSubrange(range, with: replacement)
            }
        }
        return output
    }

    static func linkified(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        let bounds = NSRange(text.startIndex..., in: text)
        for match in linkDetector?.matches(in: text, range: bounds) ?? [] {
            guard let url = match.url, isUserLink(url), let matchRange = Range(match.range, in: text),
                  let range = Range(matchRange, in: result) else { continue }
            result[range].link = url
        }
        return result
    }

    static func isUserLink(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil else { return false }
        return switch parts.scheme?.lowercased() {
        case "http", "https": parts.host?.isEmpty == false
        case "mailto": parts.host == nil && (!parts.path.isEmpty || parts.query != nil)
        default: false
        }
    }

    private static func references(in html: String) -> [(id: String, range: NSRange)] {
        contentReference?.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { match in
            guard let idRange = Range(match.range(at: 1), in: html) else { return nil }
            let rawID = String(html[idRange])
            let decodedID = rawID.removingPercentEncoding ?? rawID
            let id = decodedID.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            return (id, match.range)
        } ?? []
    }
}
