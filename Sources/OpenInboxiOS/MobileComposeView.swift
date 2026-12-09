import ContactsUI
import SwiftUI

enum MobileComposeAction {
    case reply, replyAll, forward, editDraft

    var title: String {
        switch self {
        case .reply: "Reply"
        case .replyAll: "Reply All"
        case .forward: "Forward"
        case .editDraft: "Edit Draft"
        }
    }
}

struct MobileComposeRequest: Identifiable {
    private enum Source {
        case new(account: GoogleAccount?, sample: Bool)
        case gmail(MobileComposeAction, GmailThread, GmailMessage, GoogleAccount)
        case sample(MobileComposeAction, MailThread, MailMessage)
    }

    let id = UUID()
    private let source: Source

    static func newMessage(account: GoogleAccount? = nil, sample: Bool = false) -> Self {
        Self(source: .new(account: account, sample: sample))
    }

    static func gmail(
        _ action: MobileComposeAction, thread: GmailThread, message: GmailMessage, account: GoogleAccount
    ) -> Self {
        Self(source: .gmail(action, thread, message, account))
    }

    static func sample(_ action: MobileComposeAction, thread: MailThread, message: MailMessage) -> Self {
        Self(source: .sample(action, thread, message))
    }

    var title: String {
        switch source {
        case .new(_, let sample): sample ? "Sample Message" : "New Message"
        case .gmail(let action, _, _, _), .sample(let action, _, _): action.title
        }
    }

    var forwardsAttachments: Bool {
        if case .gmail(.forward, _, let message, _) = source { return message.hasAttachment }
        return false
    }

    @MainActor
    func prepare(mailbox: GmailMailbox, authentication: GoogleOAuth) async throws -> ComposeRequest {
        switch source {
        case let .new(account, sample):
            return ComposeRequest(account: account, isSample: sample)
        case let .sample(action, thread, message):
            let correspondent = message.isOutgoing
                ? thread.messages.last { !$0.isOutgoing }?.address ?? ""
                : message.address
            return ComposeRequest(
                account: nil,
                to: action == .forward ? "" : correspondent,
                subject: action == .forward ? Self.forwardSubject(thread.subject) : thread.subject,
                body: action == .forward
                    ? Self.forwardBody(from: message.sender, subject: thread.subject, content: message.body) : "",
                isSample: true
            )
        case let .gmail(action, thread, message, account):
            return try await gmailRequest(
                action, thread: thread, message: message, account: account,
                mailbox: mailbox, authentication: authentication
            )
        }
    }

    @MainActor
    private func gmailRequest(
        _ action: MobileComposeAction, thread: GmailThread, message: GmailMessage, account: GoogleAccount,
        mailbox: GmailMailbox, authentication: GoogleOAuth
    ) async throws -> ComposeRequest {
        let subject = message.subject ?? ""
        switch action {
        case .editDraft:
            guard message.isEditablePlainText,
                  Self.addresses(message.from).first?.caseInsensitiveCompare(account.email) == .orderedSame else {
                throw PreparationError.richDraft
            }
            guard let id = try await mailbox.draftID(for: message.id, account: account, with: authentication) else {
                throw PreparationError.missingDraft
            }
            return ComposeRequest(
                account: account, to: Self.addresses(message.to).joined(separator: ", "),
                cc: Self.addresses(message.cc).joined(separator: ", "),
                bcc: Self.addresses(message.bcc).joined(separator: ", "),
                subject: subject, body: message.plainText ?? "",
                reply: message.inReplyTo.map {
                    GmailReplyReference(threadID: thread.id, messageID: $0, references: message.references)
                },
                draftID: id, locksSender: true
            )
        case .forward:
            if message.plainText == nil, message.remoteHTMLPart != nil { throw PreparationError.formattedForward }
            return ComposeRequest(
                account: account, subject: Self.forwardSubject(subject),
                body: Self.forwardBody(from: message.from ?? "", subject: subject, content: message.plainText ?? "")
            )
        case .reply, .replyAll:
            guard let messageID = message.rfcMessageID else { throw PreparationError.missingReplyHeader }
            let primary = message.labelIDs.contains("SENT") ? message.to : message.replyTo ?? message.from
            var seen: Set<String> = [account.email.lowercased()]
            let to = Self.addresses(primary).filter { seen.insert($0.lowercased()).inserted }
            let cc = action == .replyAll
                ? (Self.addresses(message.to) + Self.addresses(message.cc)).filter { seen.insert($0.lowercased()).inserted }
                : []
            return ComposeRequest(
                account: account, to: to.joined(separator: ", "), cc: cc.joined(separator: ", "),
                subject: subject,
                reply: GmailReplyReference(threadID: thread.id, messageID: messageID, references: message.references),
                locksSender: true
            )
        }
    }

    private static func addresses(_ header: String?) -> [String] {
        RecipientAddressList.parse(header ?? "").map(\.email)
    }

    private static func forwardSubject(_ subject: String) -> String {
        subject.lowercased().hasPrefix("fwd:") ? subject : "Fwd: \(subject)"
    }

    private static func forwardBody(from: String, subject: String, content: String) -> String {
        "\n\nForwarded message\nFrom: \(from)\nSubject: \(subject)\n\n\(content)"
    }

    private enum PreparationError: LocalizedError {
        case richDraft, missingDraft, formattedForward, missingReplyHeader

        var errorDescription: String? {
            switch self {
            case .richDraft: "Open this draft in Gmail to preserve its formatting, attachments, or sender address."
            case .missingDraft: "Gmail could not find this draft. Refresh Drafts and try again."
            case .formattedForward: "Open this message in Gmail to forward the original formatting."
            case .missingReplyHeader: "Gmail needs a message ID to keep this reply in the original conversation."
            }
        }
    }
}

struct MobileComposeView: View {
    let request: MobileComposeRequest
    let mailbox: GmailMailbox
    let authentication: GoogleOAuth
    let onComplete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var session: ComposeSession?
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Group {
                if let session {
                    MobileComposer(
                        session: session, title: request.title, forwardsAttachments: request.forwardsAttachments
                    )
                } else if let failure {
                    ContentUnavailableView {
                        Label("Couldn’t Open Composer", systemImage: "envelope.badge")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("Close") { dismiss() }
                    }
                } else {
                    ProgressView("Opening composer…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(MobileTheme.background)
            .tint(MobileTheme.accent)
        }
        .presentationDragIndicator(.visible)
        .task { await prepare() }
    }

    @MainActor
    private func prepare() async {
        guard session == nil, failure == nil else { return }
        do {
            let prepared = try await request.prepare(mailbox: mailbox, authentication: authentication)
            try Task.checkCancellation()
            let directory = mailbox.recipientDirectory
            if prepared.isSample { directory.loadSample(.demo) }
            let editing = ComposeSession(
                authentication: authentication, request: prepared, recipientDirectory: directory, onSave: {}
            )
            let finish = { [onComplete, dismiss] in
                onComplete()
                dismiss()
            }
            editing.didSend = finish
            editing.didSave = finish
            session = editing
        } catch is CancellationError {
        } catch {
            failure = error.localizedDescription
        }
    }
}

private struct MobileComposer: View {
    @ObservedObject var session: ComposeSession
    @ObservedObject private var directory: RecipientDirectory
    let title: String
    let forwardsAttachments: Bool

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Field?
    @ScaledMetric(relativeTo: .subheadline) private var labelWidth = 64
    @State private var showCopies: Bool
    @State private var askToClose = false
    @State private var showsProblem = false
    @State private var contactTarget: Field?

    private enum Field: Hashable {
        case to, cc, bcc, subject, message

        var recipientKey: WritableKeyPath<ComposeSession.Fields, String>? {
            switch self {
            case .to: \.to
            case .cc: \.cc
            case .bcc: \.bcc
            case .subject, .message: nil
            }
        }
    }

    init(session: ComposeSession, title: String, forwardsAttachments: Bool) {
        self.session = session
        self.directory = session.recipientDirectory
        self.title = title
        self.forwardsAttachments = forwardsAttachments
        _showCopies = State(initialValue: session.hasCopyAddresses)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                envelope
                messageEditor
                status
            }
            .padding(16)
            .disabled(session.operation != nil)
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .background {
            MobileEmailContactPicker(isPresented: contactTarget != nil, onFinish: acceptContact)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .interactiveDismissDisabled(session.isDirty || session.operation != nil || contactTarget != nil)
        .confirmationDialog("Close this message?", isPresented: $askToClose, titleVisibility: .visible) {
            if session.canSave { Button("Save Draft") { submit(.save) } }
            Button(session.draftID == nil ? "Discard Message" : "Discard Changes", role: .destructive) {
                dismiss()
            }
            Button("Keep Editing", role: .cancel) {}
        }
        .alert("Gmail Couldn’t Complete the Request", isPresented: $showsProblem) {
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text(session.problem ?? "")
        }
        .onChange(of: session.problem) { _, problem in
            if problem != nil { showsProblem = true }
        }
        .task(id: session.sender?.id) {
            guard let id = session.sender?.id else { return }
            await directory.refresh(for: id, authentication: session.authentication)
        }
    }

    private var envelope: some View {
        VStack(spacing: 0) {
            row("From") { sender }
            Divider()
            row("To") {
                HStack(spacing: 4) {
                    addressField("To", field: .to, text: $session.fields.to)
                    if !showCopies {
                        Button("Cc/Bcc") {
                            showCopies = true
                            focus = .cc
                        }
                        .buttonStyle(.plain)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(MobileTheme.accent)
                    }
                    contactsButton("To", field: .to)
                }
            }
            suggestions(field: .to, text: $session.fields.to)
            if showCopies {
                Divider()
                row("Cc") {
                    HStack(spacing: 4) {
                        addressField("Cc", field: .cc, text: $session.fields.cc)
                        contactsButton("Cc", field: .cc)
                    }
                }
                suggestions(field: .cc, text: $session.fields.cc)
                Divider()
                row("Bcc") {
                    HStack(spacing: 4) {
                        addressField("Bcc", field: .bcc, text: $session.fields.bcc)
                        contactsButton("Bcc", field: .bcc)
                    }
                }
                suggestions(field: .bcc, text: $session.fields.bcc)
            }
            Divider()
            row("Subject") {
                if session.request.reply != nil {
                    Text(session.fields.subject.isEmpty ? "No subject" : session.fields.subject)
                        .accessibilityLabel("Subject, \(session.fields.subject)")
                } else {
                    TextField("Subject", text: $session.fields.subject)
                        .focused($focus, equals: .subject)
                        .submitLabel(.next)
                        .onSubmit { focus = .message }
                        .accessibilityIdentifier("compose-subject")
                }
            }
        }
        .padding(.horizontal, 14)
        .background(MobileTheme.surface, in: RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18).strokeBorder(MobileTheme.border)
                .allowsHitTesting(false)
        }
    }

    private var messageEditor: some View {
        TextField("Write your message…", text: $session.fields.message, axis: .vertical)
            .font(.body)
            .lineLimit(9...)
            .focused($focus, equals: .message)
            .accessibilityLabel("Message body")
            .accessibilityIdentifier("compose-body")
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(16)
            .background(MobileTheme.surface, in: RoundedRectangle(cornerRadius: 18))
            .overlay {
                RoundedRectangle(cornerRadius: 18).strokeBorder(MobileTheme.border)
                    .allowsHitTesting(false)
            }
    }

    private var sender: some View {
        HStack(spacing: 8) {
            Circle().fill(MobileTheme.accent).frame(width: 8, height: 8).accessibilityHidden(true)
            if session.request.isSample {
                Text(Mailbox.sampleAddress)
                    .accessibilityLabel("From, \(Mailbox.sampleAddress)")
            } else if session.senderLocked || session.authentication.accounts.count <= 1 {
                let email = session.sender?.email ?? "Account unavailable"
                Text(email)
                    .accessibilityLabel("From, \(email)")
            } else {
                Picker("From", selection: $session.fields.senderID) {
                    Text("Choose account").tag(nil as String?)
                    ForEach(session.authentication.accounts) { account in
                        Text(account.email).tag(Optional(account.id))
                    }
                }
                .labelsHidden()
            }
        }
        .foregroundStyle(.secondary)
        .font(.subheadline)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Close", systemImage: "xmark") {
                if session.isDirty { askToClose = true } else { dismiss() }
            }
            .labelStyle(.iconOnly)
            .disabled(session.operation != nil)
            .accessibilityIdentifier("compose-close")
        }
        ToolbarItem(placement: .confirmationAction) {
            if session.operation != nil {
                ProgressView().accessibilityLabel(session.operation?.label ?? "Working")
            } else {
                Button("Send", systemImage: "arrow.up.circle.fill") { submit(.send) }
                    .labelStyle(.iconOnly)
                    .font(.title2.weight(.semibold))
                    .disabled(!session.canSend)
                    .accessibilityIdentifier("compose-send")
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        if let problem = session.problem {
            statusLabel(problem, icon: "exclamationmark.circle", color: .red)
        } else if session.request.isSample {
            statusLabel("Connect Gmail to send or save drafts.", icon: "info.circle")
        } else if forwardsAttachments {
            statusLabel("Forwarding the message text only.", icon: "paperclip")
        }
    }

    private func statusLabel(_ text: String, icon: String, color: Color = .secondary) -> some View {
        Label(text, systemImage: icon)
            .font(.footnote)
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
    }

    private func row<Content: View>(_ name: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(name)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: labelWidth, alignment: .leading)
                .accessibilityHidden(true)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 48)
    }

    private func addressField(_ name: String, field: Field, text: Binding<String>) -> some View {
        TextField(name, text: text, prompt: Text("Email address"))
            .keyboardType(.emailAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($focus, equals: field)
            .submitLabel(.next)
            .onSubmit {
                switch field {
                case .to where showCopies: focus = .cc
                case .cc: focus = .bcc
                default: focus = session.request.reply == nil ? .subject : .message
                }
            }
            .accessibilityIdentifier("compose-\(name.lowercased())")
    }

    private func contactsButton(_ name: String, field: Field) -> some View {
        Button {
            guard contactTarget == nil else { return }
            focus = nil
            contactTarget = field
        } label: {
            Image(systemName: "plus.circle")
                .font(.title3.weight(.medium))
                .foregroundStyle(MobileTheme.accent)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add from Contacts to \(name)")
        .accessibilityIdentifier("compose-contacts-\(name.lowercased())")
    }

    private func acceptContact(_ selection: String?) {
        let target = contactTarget
        contactTarget = nil
        guard let key = target?.recipientKey, session.operation == nil,
              let email = selection?.trimmingCharacters(in: .whitespacesAndNewlines),
              let recipient = RecipientAddressList.parse(email).first, recipient.email == email else { return }

        let existing = [session.fields.to, session.fields.cc, session.fields.bcc]
            .flatMap(RecipientAddressList.parse)
        guard !existing.contains(where: { $0.id == recipient.id }) else { return }

        let current = session.fields[keyPath: key].trimmingCharacters(in: .whitespacesAndNewlines)
        if current.isEmpty {
            session.fields[keyPath: key] = recipient.email
        } else {
            let separator = current.last == "," || current.last == ";" ? " " : ", "
            session.fields[keyPath: key] = current + separator + recipient.email
        }
    }

    @ViewBuilder
    private func suggestions(field: Field, text: Binding<String>) -> some View {
        if focus == field, let accountID = session.directoryAccountID {
            let value = text.wrappedValue
            let separator = value.lastIndex { $0 == "," || $0 == ";" }
            let prefix = value[..<(separator.map { value.index(after: $0) } ?? value.startIndex)]
            let query = value.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            if !query.isEmpty {
                let chosen = RecipientAddressList.parse(String(prefix)).map(\.email)
                ForEach(directory.search(query, accountID: accountID, excluding: Set(chosen)).prefix(4)) { item in
                    Button {
                        let remaining = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
                        text.wrappedValue = remaining + (remaining.isEmpty ? "" : " ") + item.email + ", "
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name.isEmpty ? item.email : item.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            if !item.name.isEmpty {
                                Text(item.email).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                        .padding(.leading, labelWidth + 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("compose-recipient-suggestion")
                }
            }
        }
    }

    private func submit(_ operation: ComposeSession.Operation) {
        focus = nil
        session.submit(operation)
    }
}

private struct MobileEmailContactPicker: UIViewControllerRepresentable {
    let isPresented: Bool
    let onFinish: (String?) -> Void

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func updateUIViewController(_ presenter: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.onFinish = onFinish
        guard isPresented, coordinator.picker == nil, presenter.viewIfLoaded?.window != nil else { return }

        // The system picker must be presented modally by UIKit.
        let picker = CNContactPickerViewController()
        picker.delegate = coordinator
        picker.displayedPropertyKeys = [CNContactEmailAddressesKey]
        picker.predicateForEnablingContact = NSPredicate(format: "emailAddresses.@count > 0")
        picker.predicateForSelectionOfContact = NSPredicate(format: "emailAddresses.@count == 1")
        picker.predicateForSelectionOfProperty = NSPredicate(format: "key == %@", CNContactEmailAddressesKey)
        picker.presentationController?.delegate = coordinator
        coordinator.picker = picker
        presenter.present(picker, animated: true)
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency CNContactPickerDelegate, UIAdaptivePresentationControllerDelegate {
        weak var picker: CNContactPickerViewController?
        var onFinish: ((String?) -> Void)?

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
            let address = contact.isKeyAvailable(CNContactEmailAddressesKey)
                ? contact.emailAddresses.first?.value as String? : nil
            finish(picker, email: address)
        }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contactProperty: CNContactProperty) {
            finish(picker, email: contactProperty.key == CNContactEmailAddressesKey ? contactProperty.value as? String : nil)
        }

        func contactPickerDidCancel(_ picker: CNContactPickerViewController) {
            finish(picker, email: nil)
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            finish(presentationController.presentedViewController, email: nil)
        }

        private func finish(_ presented: UIViewController, email: String?) {
            guard picker === presented else { return }
            picker = nil
            onFinish?(email)
        }
    }
}
