import SwiftUI

struct DisplayLabel: Identifiable {
    let id: String
    let title: String
    let color: Color
    let textColor: Color?

    init(id: String, title: String, color: Color) {
        self.id = id
        self.title = title
        self.color = color
        textColor = nil
    }

    init(_ label: MailLabel) {
        id = label.id
        title = label.name
        textColor = InboxTheme.color("OpenInboxSampleLabelText", light: 0xFFFFFF, dark: 0x111827)
        switch label.color {
        case "purple": color = AccountSwatch.purple.color
        case "orange": color = AccountSwatch.orange.color
        case "cyan": color = AccountSwatch.teal.color
        case "blue": color = AccountSwatch.blue.color
        default: color = InboxTheme.accent
        }
    }

    init(_ label: GmailLabel) {
        self.init(label, fallbackColor: nil)
    }

    init(_ label: GmailLabel, fallbackColor: Color?) {
        id = label.id
        title = label.name
        if let background = Color(gmailHex: label.color?.backgroundColor) {
            color = background
            textColor = Self.readableText(Color(gmailHex: label.color?.textColor), on: background)
        } else {
            color = fallbackColor ?? InboxTheme.accent
            textColor = nil
        }
    }

    private static func readableText(_ requested: Color?, on background: Color) -> Color {
        guard let backgroundLight = relativeLuminance(background) else { return requested ?? .primary }
        if let requested, let textLight = relativeLuminance(requested),
           (max(backgroundLight, textLight) + 0.05) / (min(backgroundLight, textLight) + 0.05) >= 4.5 {
            return requested
        }
        let blackContrast = (backgroundLight + 0.05) / 0.05
        let whiteContrast = 1.05 / (backgroundLight + 0.05)
        return blackContrast >= whiteContrast ? .black : .white
    }

    private static func relativeLuminance(_ color: Color) -> Double? {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func linear(_ component: CGFloat) -> Double {
            let value = Double(component)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
    }
}

struct ConversationRow: View {
    let sender: String
    let subject: String
    let date: Date?
    let snippet: String
    let account: String?
    var accountColor: Color? = nil
    let isUnread: Bool
    let isStarred: Bool
    let hasAttachment: Bool
    let count: Int?
    let labels: [DisplayLabel]
    let selected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(isUnread ? InboxTheme.accent : .clear)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
                .padding(.top, 6)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(sender)
                        .font(.callout.weight(isUnread ? .bold : .semibold))
                        .lineLimit(1)
                    if let count, count > 1 {
                        Text("\(count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("\(count) messages")
                    }
                    Spacer(minLength: 2)
                    if hasAttachment {
                        Image(systemName: "paperclip")
                            .imageScale(.small)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Attachment")
                    }
                    if isStarred {
                        Image(systemName: "star.fill")
                            .imageScale(.small)
                            .foregroundStyle(InboxTheme.starred)
                            .accessibilityLabel("Starred")
                    }
                    if let date {
                        Text(date, format: .dateTime.month(.abbreviated).day())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                Text(subject)
                    .font(.callout.weight(isUnread ? .semibold : .regular))
                    .lineLimit(1)
                if !snippet.isEmpty {
                    Text(snippet)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if account != nil || !labels.isEmpty {
                    HStack(spacing: 5) {
                        if let account {
                            AccountBadge(account: account, color: accountColor)
                                .font(.caption2)
                                .frame(maxWidth: 128, alignment: .leading)
                                .layoutPriority(1)
                        }
                        Spacer(minLength: 0)
                        ForEach(Array(labels.prefix(2))) { item in
                            LabelPill(item: item)
                        }
                    }
                    .padding(.top, 3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .background(
            selected ? InboxTheme.selection : .clear,
            in: RoundedRectangle(cornerRadius: 7)
        )
        .contentShape(Rectangle())
    }
}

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

struct ConversationReader: View {
    let subject: String
    let account: String
    var accountColor: Color? = nil
    let labels: [DisplayLabel]
    let messages: [ReaderMessage]
    var saveAttachment: ((GmailAttachment) -> Void)?
    var fetchInline: ((GmailAttachment) async throws -> Data)?
    var fetchHTML: ((GmailHTMLPart) async throws -> String)?

    @State private var expandedMessages: [String: Bool] = [:]
    @State private var historyExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            heading
            Rectangle().fill(InboxTheme.divider).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if messages.count > 6, let first = messages.first {
                        messageRow(first)
                        historyDisclosure
                        if historyExpanded {
                            ForEach(messages.dropFirst().dropLast(3)) { messageRow($0) }
                        }
                        ForEach(messages.suffix(3)) { messageRow($0) }
                    } else {
                        ForEach(messages) { messageRow($0) }
                    }
                }
                .frame(maxWidth: 820, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .accessibilityLabel("Conversation messages")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(InboxTheme.readerBackground)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversation reader")
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Text(subject)
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if messages.count > 1 {
                    Button {
                        toggleAllMessages()
                    } label: {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.callout.weight(.medium))
                            .frame(width: 25, height: 25)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(expansionTitle)
                    .help(expansionTitle)
                }
            }
            HStack(spacing: 7) {
                if messages.count > 1 {
                    Text("\(messages.count) messages").fixedSize()
                    Circle().fill(.secondary).frame(width: 3, height: 3).accessibilityHidden(true)
                }
                AccountBadge(account: account, color: accountColor)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !labels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(labels) { item in
                            LabelPill(item: item)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(InboxTheme.readerBackground)
    }

    private var allExpanded: Bool { messages.allSatisfy { isExpanded($0.id) } }
    private var expansionTitle: String { allExpanded ? "Collapse earlier messages" : "Expand all messages" }

    private var historyDisclosure: some View {
        Button {
            historyExpanded.toggle()
        } label: {
            Label(
                historyExpanded ? "Hide \(messages.count - 4) earlier messages" : "Show \(messages.count - 4) earlier messages",
                systemImage: "clock.arrow.circlepath"
            )
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(InboxTheme.selection.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .foregroundStyle(InboxTheme.accent)
        .padding(.leading, 39)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func messageRow(_ message: ReaderMessage) -> some View {
        VStack(spacing: 0) {
            MessageCard(
                message: message, expanded: Binding(
                    get: { isExpanded(message.id) },
                    set: { expandedMessages[message.id] = $0 }
                ), earlierSenders: isExpanded(message.id) ? earlierSenders(before: message.id) : [],
                saveAttachment: saveAttachment, fetchInline: fetchInline, fetchHTML: fetchHTML
            )
            if message.id != messages.last?.id {
                Rectangle().fill(InboxTheme.divider).frame(height: 1).padding(.leading, 39)
            }
        }
    }

    private func isExpanded(_ id: String) -> Bool {
        expandedMessages[id] ?? (id == messages.last?.id)
    }

    private func earlierSenders(before id: String) -> [String] {
        let earlier = messages.prefix { $0.id != id }
        return Set(earlier.compactMap(\.senderEmail)).sorted()
    }

    private func toggleAllMessages() {
        let expand = !allExpanded
        historyExpanded = expand
        expandedMessages = expand ? Dictionary(uniqueKeysWithValues: messages.map { ($0.id, true) }) : [:]
    }
}

struct GmailReader: View {
    let row: GmailConversation
    var accountColor: Color? = nil
    let labels: [DisplayLabel]
    let mailbox: GmailMailbox
    let authentication: GoogleOAuth
    let didOpen: (GmailThread) -> Void

    @State private var loaded: GmailThread?
    @State private var failure: String?
    @State private var retry = 0
    @State private var attachmentError: String?

    private struct LoadKey: Hashable {
        let retry: Int
        let newestMessageID: String?
    }

    var body: some View {
        Group {
            if let thread = loaded {
                ConversationReader(
                    subject: thread.messages.compactMap(\.subject).first { !$0.isEmpty } ?? row.subject,
                    account: row.account.email,
                    accountColor: accountColor,
                    labels: labels,
                    messages: thread.messages.map(ReaderMessage.init),
                    saveAttachment: saveAttachment,
                    fetchInline: { try await mailbox.download($0, for: row.account, with: authentication) },
                    fetchHTML: { try await mailbox.downloadBody($0, for: row.account, with: authentication) }
                )
            } else if let failure {
                VStack(spacing: 11) {
                    emptyState("Conversation unavailable", icon: "exclamationmark.circle", message: failure)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Try Again") { retry += 1 }
                }
            } else {
                ProgressView("Opening conversation…")
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert(
            "Attachment unavailable",
            isPresented: Binding(get: { attachmentError != nil }, set: { if !$0 { attachmentError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(attachmentError ?? "")
        }
        .task(id: LoadKey(retry: retry, newestMessageID: row.metadata?.messages.last?.id)) {
            failure = nil
            do {
                let result = try await mailbox.open(row, with: authentication)
                try Task.checkCancellation()
                loaded = result
                didOpen(result)
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    private func saveAttachment(_ attachment: GmailAttachment) {
        let panel = NSSavePanel()
        let name = (attachment.filename as NSString).lastPathComponent
        panel.nameFieldStringValue = name.isEmpty || name == "." || name == ".." ? "Attachment" : name
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            Task { @MainActor in
                do {
                    let data = try await mailbox.download(attachment, for: row.account, with: authentication)
                    try data.write(to: destination, options: .atomic)
                } catch {
                    attachmentError = error.localizedDescription
                }
            }
        }
    }
}

private struct MessageCard: View {
    let message: ReaderMessage
    @Binding var expanded: Bool
    let earlierSenders: [String]
    let saveAttachment: ((GmailAttachment) -> Void)?
    let fetchInline: ((GmailAttachment) async throws -> Data)?
    let fetchHTML: ((GmailHTMLPart) async throws -> String)?
    @State private var detailsExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            header
            if expanded {
                if detailsExpanded { details.padding(.leading, 39) }
                VStack(alignment: .leading, spacing: 10) {
                    attachments
                    MessageBodyView(
                        message: message, fetchInline: fetchInline, fetchHTML: fetchHTML, earlierSenders: earlierSenders
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(senderTint.opacity(0.42))
                        .frame(width: 2)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
            }
        }
        .padding(.vertical, expanded ? 12 : 8)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 7) {
            Button {
                expanded.toggle()
            } label: {
                HStack(alignment: .top, spacing: 9) {
                    avatar
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(message.isOutgoing ? "You" : message.sender)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            Spacer(minLength: 3)
                            if let date = message.date {
                                Text(date, format: .dateTime.month(.abbreviated).day().hour().minute())
                                    .fixedSize()
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if message.hasAttachment && !expanded {
                                Image(systemName: "paperclip")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Attachment")
                            }
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        if expanded, let recipient = message.recipient, !recipient.isEmpty {
                            Text("To \(recipient)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if !expanded, let preview = message.preview {
                            Text(preview)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(message.address ?? message.sender)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded && [message.address, message.recipient, message.cc].contains(where: { $0?.isEmpty == false }) {
                Button {
                    detailsExpanded.toggle()
                } label: {
                    Image(systemName: detailsExpanded ? "info.circle.fill" : "info.circle")
                        .frame(width: 19, height: 19)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(detailsExpanded ? "Hide message details" : "Show message details")
                .help(detailsExpanded ? "Hide message details" : "Show message details")
            }
        }
    }

    private var avatar: some View {
        Text(initials)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.primary)
            .frame(width: 30, height: 30)
            .background(senderTint.opacity(0.28), in: Circle())
            .overlay { Circle().strokeBorder(senderTint.opacity(0.60), lineWidth: 1) }
            .accessibilityHidden(true)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            detail("From", message.address)
            detail("To", message.recipient)
            detail("Cc", message.cc)
        }
        .font(.caption)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(InboxTheme.chromeBackground, in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private func detail(_ title: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
                Text(value)
            }
        }
    }

    @ViewBuilder
    private var attachments: some View {
        let files = message.files
        if let saveAttachment, !files.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(files) { attachment in
                        Button {
                            saveAttachment(attachment)
                        } label: {
                            Label(attachment.filename, systemImage: "arrow.down.doc")
                                .font(.caption)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(InboxTheme.chromeBackground, in: RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .disabled(!attachment.isDownloadable)
                        .help("Save \(attachment.filename)")
                    }
                }
            }
            .accessibilityLabel("Attachments")
        } else if message.hasAttachment && message.attachments.isEmpty {
            Label("Attachment", systemImage: "paperclip")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var senderTint: Color {
        if message.isOutgoing { return InboxTheme.accent }
        let palette: [AccountSwatch] = [.purple, .teal, .orange, .green, .rose, .amber, .blue]
        let value = (message.address ?? message.sender).lowercased().utf8.reduce(UInt32(0)) { hash, byte in
            hash &* 31 &+ UInt32(byte)
        }
        return palette[Int(value % UInt32(palette.count))].color
    }

    private var initials: String {
        let pieces = message.sender.split(separator: ",", maxSplits: 1)
        let name = pieces.count == 2 ? pieces.reversed().joined(separator: " ") : message.sender
        let letters = name.split(whereSeparator: { $0.isWhitespace || $0 == "@" || $0 == "." })
            .prefix(2).compactMap { $0.first(where: \.isLetter) }.map(String.init).joined().uppercased()
        return letters.isEmpty ? "?" : letters
    }
}

private struct AccountBadge: View {
    let account: String
    let color: Color?

    var body: some View {
        HStack(spacing: 5) {
            if let color {
                RoundedRectangle(cornerRadius: 2)
                    .fill(color)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
            Text(account)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .help(account)
    }
}

struct LabelPill: View {
    let item: DisplayLabel

    var body: some View {
        HStack(spacing: 4) {
            if item.textColor == nil {
                Circle().fill(item.color).frame(width: 5, height: 5).accessibilityHidden(true)
            }
            Text(item.title)
                .lineLimit(1)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(item.textColor ?? .primary)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(item.textColor == nil ? item.color.opacity(0.11) : item.color, in: Capsule())
        .help(item.title)
    }
}

func emptyState(_ title: String, icon: String, message: String) -> some View {
    VStack(spacing: 7) {
        Image(systemName: icon)
            .font(.system(size: 25, weight: .light))
            .foregroundStyle(InboxTheme.accent)
            .accessibilityHidden(true)
        Text(title).font(.headline)
        Text(message)
            .multilineTextAlignment(.center)
            .foregroundStyle(.secondary)
    }
    .padding(25)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
}
