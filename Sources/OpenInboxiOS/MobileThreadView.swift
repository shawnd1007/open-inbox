import SwiftUI
import UIKit

struct MobileThreadView: View {
    let item: MobileConversation
    @ObservedObject var mailbox: GmailMailbox
    let authentication: GoogleOAuth
    let onAction: (MobileMailAction, MobileConversation) -> Void
    @Binding var composeDraft: MobileInlineDraft?
    let onComposeComplete: (ComposeSession.Operation) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var thread: GmailThread?
    @State private var loadError: String?
    @State private var actionError: ReaderError?
    @State private var retry = 0
    @State private var messageExpansion: [String: Bool] = [:]
    @State private var draftReveal = 0
    @State private var composeRefresh: ComposeRefresh?
    @State private var readerUnread: Bool?
    @State private var changingReadStatus = false
    @State private var downloading: GmailAttachment?
    @State private var sharedAttachment: SharedAttachment?
    @State private var attachmentDirectory: URL?

    var body: some View {
        Group {
            switch item {
            case .sample(let sample):
                conversation(
                    sample.messages.map { ReaderMessage($0, hasAttachment: sample.hasAttachment && $0.id == sample.messages.last?.id) }
                )
            case .gmail:
                if let loadError {
                    ContentUnavailableView {
                        Label("Couldn’t open conversation", systemImage: "exclamationmark.envelope")
                    } description: {
                        Text(loadError)
                    } actions: {
                        Button("Try Again") { retry += 1 }
                            .buttonStyle(.borderedProminent)
                    }
                } else if let thread {
                    conversation(thread.messages.map(ReaderMessage.init))
                } else {
                    ProgressView("Opening conversation…")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MobileTheme.background)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) { actionBar }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { conversationMenu }
        }
        .task(id: retry) { await openConversation() }
        .task(id: composeRefresh) {
            if let composeRefresh { await refreshAfterCompose(composeRefresh.operation) }
        }
        .task(id: downloading) {
            if let downloading { await prepareAttachment(downloading) }
        }
        .sheet(item: $sharedAttachment, onDismiss: removeSharedAttachment) { attachment in
            AttachmentActivityView(url: attachment.url)
                .presentationDetents([.medium, .large])
        }
        .alert(actionError?.title ?? "", isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError?.message ?? "")
        }
    }

    private var currentItem: MobileConversation {
        guard case .gmail(let row) = item else { return item }
        if let updated = mailbox.conversations.first(where: { $0.id == row.id }) { return .gmail(updated) }
        guard let thread else { return item }
        return .gmail(GmailConversation(account: row.account, reference: row.reference, metadata: thread))
    }

    private var gmailRow: GmailConversation? {
        if case .gmail(let row) = currentItem { return row }
        return nil
    }

    private var accountName: String { gmailRow?.account.email ?? "Sample Mailbox" }
    private var isUnread: Bool { readerUnread ?? currentItem.isUnread }

    private var labels: [ReaderLabel] {
        switch currentItem {
        case .sample(let sample):
            return Mailbox.demo.labels.filter { sample.labelIDs.contains($0.id) }.map {
                ReaderLabel(id: $0.id, name: $0.name, tint: MobileTheme.tint($0.name))
            }
        case .gmail(let row):
            return mailbox.labels[row.account.id, default: []]
                .filter { $0.type.lowercased() == "user" && row.labelIDs.contains($0.id) }
                .map {
                    ReaderLabel(id: $0.id, name: $0.name, tint: MobileTheme.labelColor($0.color?.backgroundColor, name: $0.name))
                }
        }
    }

    private func conversation(_ messages: [ReaderMessage]) -> some View {
        let draft = composeDraft
        let anchor = draft?.request.anchorMessageID.flatMap { id in
            messages.contains { $0.id == id } ? id : nil
        }
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    subjectHeader(count: messages.count)
                    if let draft, anchor == nil {
                        inlineEditor(draft)
                            .id(ThreadScrollTarget.detachedEditor)
                    }
                    ForEach(messages) { message in
                        VStack(alignment: .leading, spacing: 10) {
                            if let draft, anchor == message.id { inlineEditor(draft) }
                            messageCard(message, in: messages)
                        }
                        .id(ThreadScrollTarget.message(message.id))
                    }
                }
                .frame(maxWidth: 680)
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .accessibilityLabel("Conversation messages")
            .task(id: DraftPlacement(draftID: draft?.id, anchor: anchor, reveal: draftReveal)) {
                guard draft != nil else { return }
                if let anchor { messageExpansion[anchor] = true }
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                    proxy.scrollTo(anchor.map(ThreadScrollTarget.message) ?? .detachedEditor, anchor: .top)
                }
            }
        }
    }

    private func messageCard(_ message: ReaderMessage, in messages: [ReaderMessage]) -> some View {
        MobileMessageCard(
            message: message,
            expanded: Binding(
                get: { messageExpansion[message.id] ?? (message.id == messages.last?.id) },
                set: { messageExpansion[message.id] = $0 }
            ),
            earlierSenders: Set(messages.prefix { $0.id != message.id }.compactMap(\.senderEmail)).sorted(),
            fetchInline: gmailRow.map { row in
                { try await mailbox.download($0, for: row.account, with: authentication) }
            },
            fetchHTML: gmailRow.map { row in
                { try await mailbox.downloadBody($0, for: row.account, with: authentication) }
            },
            downloading: downloading,
            share: { downloading = $0 },
            compose: { compose($0, messageID: message.id) },
            isDraft: thread?.messages.first { $0.id == message.id }?.labelIDs.contains("DRAFT") == true
        )
    }

    private func inlineEditor(_ draft: MobileInlineDraft) -> some View {
        MobileComposeView(
            draft: draft, mailbox: mailbox, authentication: authentication,
            onClose: {
                if composeDraft?.id == draft.id { composeDraft = nil }
            },
            onComplete: { operation in
                onComposeComplete(operation)
                if gmailRow != nil { composeRefresh = ComposeRefresh(operation: operation) }
            }
        )
        .id(draft.id)
    }

    private func subjectHeader(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(thread?.messages.compactMap(\.subject).first { !$0.isEmpty } ?? item.subject)
                .font(.largeTitle.weight(.bold))
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Image(systemName: "tray")
                    .foregroundStyle(MobileTheme.accent)
                    .accessibilityHidden(true)
                Text(accountName)
                    .lineLimit(1)
                if count > 1 {
                    Text("·")
                        .accessibilityHidden(true)
                    Text("\(count) messages")
                        .fixedSize()
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            if !labels.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(labels) { label in
                            Label(label.name, systemImage: "tag.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(label.tint.opacity(0.19), in: Capsule())
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var actionBar: some View {
        HStack(spacing: 9) {
            if currentItem.isTrashed {
                actionButton("Restore", icon: "tray.and.arrow.up", action: .restore)
            } else {
                let inInbox = currentItem.isInInbox
                actionButton(inInbox ? "Archive" : "Move to Inbox", icon: inInbox ? "archivebox" : "tray.and.arrow.down",
                             action: inInbox ? .archive : .moveToInbox)
                actionButton("Move to Trash", icon: "trash", action: .trash)
            }
            Spacer(minLength: 8)
            if let messageID = lastMessageID ?? composeDraft?.request.anchorMessageID {
                let editingDraft = thread?.messages.last?.labelIDs.contains("DRAFT") == true
                let hasLocalDraft = composeDraft != nil
                Button {
                    compose(editingDraft ? .editDraft : .reply, messageID: messageID)
                } label: {
                    Label(hasLocalDraft ? "Resume Draft" : (editingDraft ? "Edit Draft" : "Reply"),
                          systemImage: hasLocalDraft || editingDraft ? "square.and.pencil" : "arrowshape.turn.up.left")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(MobileTheme.accent)
                .accessibilityIdentifier("mobile.thread.reply")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.bar)
    }

    private func actionButton(_ title: String, icon: String, action: MobileMailAction) -> some View {
        Button {
            onAction(action, currentItem)
        } label: {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(MobileTheme.accent)
        .accessibilityLabel(title)
    }

    private var conversationMenu: some View {
        Menu {
            Button {
                if let row = gmailRow {
                    let shouldMarkUnread = !isUnread
                    Task { await updateReadStatus(unread: shouldMarkUnread, on: row) }
                } else {
                    onAction(.toggleRead, currentItem)
                }
            } label: {
                Label(isUnread ? "Mark as Read" : "Mark as Unread",
                      systemImage: isUnread ? "envelope.open" : "envelope.badge")
            }
            .disabled(changingReadStatus || (gmailRow != nil && thread == nil))
            Button {
                onAction(.toggleStar, currentItem)
            } label: {
                Label(currentItem.isStarred ? "Remove Star" : "Star", systemImage: currentItem.isStarred ? "star.slash" : "star")
            }
            Button { onAction(.labels, currentItem) } label: {
                Label("Edit Labels", systemImage: "tag")
            }
            if let lastMessageID, thread?.messages.last?.labelIDs.contains("DRAFT") != true {
                Button { compose(.replyAll, messageID: lastMessageID) } label: {
                    Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
                }
                Button { compose(.forward, messageID: lastMessageID) } label: {
                    Label("Forward", systemImage: "arrowshape.turn.up.right")
                }
            }
        } label: {
            Label("More Actions", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
        }
    }

    private var lastMessageID: String? {
        switch item {
        case .sample(let sample): sample.messages.last?.id
        case .gmail: thread?.messages.last?.id
        }
    }

    private func openConversation() async {
        loadError = nil
        do {
            if let row = gmailRow {
                let result = try await mailbox.open(row, with: authentication)
                try Task.checkCancellation()
                thread = result
                let unread = result.messages.contains { $0.labelIDs.contains("UNREAD") }
                readerUnread = unread
                if unread { await updateReadStatus(unread: false, on: row) }
            } else if currentItem.isUnread {
                onAction(.toggleRead, currentItem)
            }
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func updateReadStatus(unread: Bool, on row: GmailConversation) async {
        guard !changingReadStatus else { return }
        changingReadStatus = true
        defer { changingReadStatus = false }
        do {
            try await mailbox.changeLabels(on: row, add: unread ? ["UNREAD"] : [], remove: unread ? [] : ["UNREAD"],
                                           with: authentication)
            readerUnread = unread
        } catch {
            if !Task.isCancelled {
                actionError = ReaderError(title: "Couldn’t update read status", message: error.localizedDescription)
            }
        }
    }

    private func compose(_ action: MobileComposeAction, messageID: String) {
        if composeDraft != nil {
            draftReveal += 1
            return
        }
        let request: MobileComposeRequest
        switch item {
        case .sample(let sample):
            guard let message = sample.messages.first(where: { $0.id == messageID }) else { return }
            request = .sample(action, thread: sample, message: message)
        case .gmail(let row):
            guard let thread, let message = thread.messages.first(where: { $0.id == messageID }) else { return }
            request = .gmail(action, thread: thread, message: message, account: row.account)
        }
        composeDraft = MobileInlineDraft(request: request)
    }

    private func refreshAfterCompose(_ operation: ComposeSession.Operation) async {
        guard let row = gmailRow else { return }
        do {
            let result = try await mailbox.open(row, with: authentication)
            try Task.checkCancellation()
            thread = result
        } catch {
            guard !Task.isCancelled else { return }
            let title = operation == .send ? "Message sent. Couldn’t refresh conversation." : "Draft saved. Couldn’t refresh conversation."
            actionError = ReaderError(title: title, message: error.localizedDescription)
        }
    }

    private func prepareAttachment(_ attachment: GmailAttachment) async {
        defer { if downloading?.id == attachment.id { downloading = nil } }
        guard let row = gmailRow else { return }
        do {
            let data = try await mailbox.download(attachment, for: row.account, with: authentication)
            try Task.checkCancellation()
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let filename = (attachment.filename as NSString).lastPathComponent
            let safeName = ["", ".", "..", "/"].contains(filename) ? "Attachment" : filename
            let url = directory.appending(path: safeName, directoryHint: .notDirectory)
            do {
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                attachmentDirectory = directory
                sharedAttachment = SharedAttachment(url: url)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        } catch {
            if !Task.isCancelled {
                actionError = ReaderError(title: "Couldn’t share attachment", message: error.localizedDescription)
            }
        }
    }

    private func removeSharedAttachment() {
        if let attachmentDirectory { try? FileManager.default.removeItem(at: attachmentDirectory) }
        attachmentDirectory = nil
    }

    private struct SharedAttachment: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private struct ReaderLabel: Identifiable {
        let id: String
        let name: String
        let tint: Color
    }

    private struct ReaderError {
        let title: String
        let message: String
    }

    private enum ThreadScrollTarget: Hashable {
        case message(String)
        case detachedEditor
    }

    private struct DraftPlacement: Equatable {
        let draftID: UUID?
        let anchor: String?
        let reveal: Int
    }

    private struct ComposeRefresh: Equatable {
        let id = UUID()
        let operation: ComposeSession.Operation
    }
}

private struct MobileMessageCard: View {
    let message: ReaderMessage
    @Binding var expanded: Bool
    let earlierSenders: [String]
    let fetchInline: ((GmailAttachment) async throws -> Data)?
    let fetchHTML: ((GmailHTMLPart) async throws -> String)?
    let downloading: GmailAttachment?
    let share: (GmailAttachment) -> Void
    let compose: (MobileComposeAction) -> Void
    let isDraft: Bool

    @State private var showsDetails = false

    private var sender: String { message.isOutgoing ? "You" : message.sender }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .top, spacing: 5) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
                } label: {
                    header
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("mobile.message.\(message.id)")
                if expanded { messageMenu }
            }
            if expanded {
                Divider()
                if showsDetails { details }
                MessageBodyView(message: message, fetchInline: fetchInline, fetchHTML: fetchHTML, earlierSenders: earlierSenders)
                attachments
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MobileTheme.surface, in: RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(MobileTheme.border)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            MobileAvatar(name: sender, size: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text(sender)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if expanded, let recipient = message.recipient {
                    Text("To \(recipient)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if !expanded, let preview = message.preview {
                    Text(preview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 5) {
                if let date = message.date {
                    Text(date, format: .dateTime.month(.abbreviated).day())
                        .font(.caption)
                        .lineLimit(1)
                }
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.secondary)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private var messageMenu: some View {
        Menu {
            if ![message.address, message.recipient, message.cc].compactMap({ $0 }).isEmpty {
                Button {
                    showsDetails.toggle()
                } label: {
                    Label(showsDetails ? "Hide Details" : "Show Details", systemImage: "info.circle")
                }
            }
            if isDraft {
                Button { compose(.editDraft) } label: { Label("Edit Draft", systemImage: "square.and.pencil") }
            } else {
                Button { compose(.reply) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                Button { compose(.replyAll) } label: { Label("Reply All", systemImage: "arrowshape.turn.up.left.2") }
                Button { compose(.forward) } label: { Label("Forward", systemImage: "arrowshape.turn.up.right") }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .tint(MobileTheme.accent)
        .accessibilityLabel("Message Actions")
        .accessibilityIdentifier("mobile.message.actions.\(message.id)")
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let sender = message.address { Text("From \(sender)") }
            if let recipient = message.recipient { Text("To \(recipient)") }
            if let cc = message.cc { Text("Cc \(cc)") }
            if let date = message.date { Text(date, format: .dateTime.month().day().year().hour().minute()) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(MobileTheme.inset, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var attachments: some View {
        if !message.files.isEmpty {
            VStack(spacing: 6) {
                ForEach(message.files) { file in
                    Button {
                        share(file)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "doc")
                                .font(.title3)
                                .foregroundStyle(MobileTheme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.filename)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(2)
                                if let size = file.size {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if downloading?.id == file.id {
                                ProgressView()
                            } else {
                                Image(systemName: "square.and.arrow.up")
                                    .foregroundStyle(MobileTheme.accent)
                            }
                        }
                        .padding(10)
                        .frame(minHeight: 52)
                        .background(MobileTheme.background, in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(downloading != nil || !file.isDownloadable)
                    .accessibilityHint(file.isDownloadable ? "Share or save to Files" : "File unavailable")
                }
            }
        } else if message.hasAttachment && message.attachments.isEmpty {
            Label("Attachment", systemImage: "paperclip")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct AttachmentActivityView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
