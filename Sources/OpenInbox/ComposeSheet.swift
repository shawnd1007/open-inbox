#if os(macOS)
import AppKit
#endif
import SwiftUI

struct ComposeRequest: Identifiable {
    let account: GoogleAccount?
    var to = ""
    var cc = ""
    var bcc = ""
    var subject = ""
    var body = ""
    var reply: GmailReplyReference?
    var draftID: String?
    var locksSender = false
    var isSample = false
    let id = UUID()
}

@MainActor
final class ComposeSession: ObservableObject {
    struct Fields: Equatable {
        var senderID: String?
        var to: String
        var cc: String
        var bcc: String
        var subject: String
        var message: String
    }

    enum Operation: Equatable {
        case save, send

        var label: String { self == .send ? "Sending…" : "Saving draft…" }
    }

    let authentication: GoogleOAuth
    let request: ComposeRequest
    let recipientDirectory: RecipientDirectory
    @Published var fields: Fields
    @Published private(set) var draftID: String?
    @Published private(set) var operation: Operation?
    @Published private(set) var problem: String?
    @Published private(set) var savedInGmail = false

    var didSend: (() -> Void)?
    var didSave: (() -> Void)?
    private let onSave: () -> Void
    private var original: Fields

    init(
        authentication: GoogleOAuth, request: ComposeRequest, recipientDirectory: RecipientDirectory,
        onSave: @escaping () -> Void
    ) {
        self.authentication = authentication
        self.request = request
        self.recipientDirectory = recipientDirectory
        self.onSave = onSave
        draftID = request.draftID
        let senderID = request.account?.id ?? (authentication.accounts.count == 1 ? authentication.accounts.first?.id : nil)
        let initial = Fields(
            senderID: senderID, to: request.to, cc: request.cc, bcc: request.bcc,
            subject: request.subject, message: request.body
        )
        fields = initial
        original = initial
    }

    var title: String {
        if request.isSample { return "Sample Message" }
        if request.draftID != nil { return "Edit Draft" }
        if request.reply != nil { return "Reply" }
        return "New Message"
    }

    var isDirty: Bool { fields != original }
    var senderLocked: Bool { request.locksSender || request.reply != nil || draftID != nil }

    var hasCopyAddresses: Bool {
        !fields.cc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !fields.bcc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var sender: GoogleAccount? { authentication.accounts.first { $0.id == fields.senderID } }

    var directoryAccountID: String? { request.isSample ? Mailbox.sampleAddress : sender?.id }

    var canSave: Bool { !request.isSample && operation == nil && sender != nil }

    var canSend: Bool {
        canSave && [fields.to, fields.cc, fields.bcc].contains { !Self.recipientValues($0).isEmpty }
    }

    func submit(_ action: Operation) {
        guard let sender, action == .send ? canSend : canSave else { return }
        let editing = fields
        let outgoing = GmailOutgoingMessage(
            from: sender.email, to: Self.recipientValues(editing.to), cc: Self.recipientValues(editing.cc),
            bcc: Self.recipientValues(editing.bcc), subject: editing.subject, body: editing.message,
            reply: request.reply
        )
        problem = nil
        operation = action

        Task {
            var updatedDraft = false
            do {
                switch action {
                case .save:
                    _ = try await save(outgoing, editing: editing, accountID: sender.id)
                case .send:
                    if draftID != nil {
                        let latest = try await save(outgoing, editing: editing, accountID: sender.id)
                        updatedDraft = true
                        try await authorize(for: sender.id) { try await $0.sendDraft(id: latest) }
                        self.draftID = nil
                    } else {
                        try await authorize(for: sender.id) { try await $0.send(outgoing) }
                    }
                    original = editing
                }
                operation = nil
                onSave()
                if action == .send { didSend?() }
                if action == .save { didSave?() }
            } catch {
                problem = error.localizedDescription
                operation = nil
                if updatedDraft { onSave() }
            }
        }
    }

    private func save(_ message: GmailOutgoingMessage, editing: Fields, accountID: String) async throws -> String {
        let currentDraft = draftID
        let savedDraft = try await authorize(for: accountID) { try await $0.saveDraft(message, draftID: currentDraft) }
        draftID = savedDraft
        original = editing
        savedInGmail = true
        return savedDraft
    }

    private func authorize<Value>(
        for accountID: String, perform: (GmailComposer) async throws -> Value
    ) async throws -> Value {
        do {
            let token = try await authentication.accessToken(for: accountID)
            return try await perform(GmailComposer(accessToken: token))
        } catch GmailClientError.unauthorized {
            let token = try await authentication.accessToken(for: accountID, forceRefresh: true)
            return try await perform(GmailComposer(accessToken: token))
        }
    }

    fileprivate static func recipientValues(_ input: String) -> [String] {
        input.split(whereSeparator: isRecipientSeparator)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    fileprivate static func isRecipientSeparator(_ character: Character) -> Bool {
        character == "," || character == ";"
    }
}

#if os(macOS)
struct ComposeSheet: View {
    @ObservedObject private var session: ComposeSession
    @ObservedObject private var authentication: GoogleOAuth
    @ObservedObject private var accountColors: AccountColors
    @ObservedObject private var recipientDirectory: RecipientDirectory
    @State private var showCopies: Bool
    @State private var completion: Completion?
    @State private var highlightedEmail: String?
    @FocusState private var focus: Field?

    private let accent = InboxTheme.accent
    private let divider = Color(nsColor: .separatorColor).opacity(0.55)

    private enum Field: Hashable {
        case to, cc, bcc, subject, body

        var recipientKey: WritableKeyPath<ComposeSession.Fields, String>? {
            switch self {
            case .to: \.to
            case .cc: \.cc
            case .bcc: \.bcc
            case .subject, .body: nil
            }
        }
    }

    private struct Completion {
        let field: Field
        let accountID: String
        let source: String
        let token: Range<String.Index>

        var query: String { source[token].trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    init(session: ComposeSession, accountColors: AccountColors) {
        self.session = session
        authentication = session.authentication
        self.accountColors = accountColors
        recipientDirectory = session.recipientDirectory
        _showCopies = State(initialValue: session.hasCopyAddresses)
    }

    var body: some View {
        VStack(spacing: 0) {
            addressing.zIndex(1)
            Rectangle().fill(divider).frame(height: 1).accessibilityHidden(true)
            editor
            Rectangle().fill(divider).frame(height: 1).accessibilityHidden(true)
            actions
        }
        .frame(minWidth: 550, minHeight: 430)
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(accent)
        .background {
            RecipientKeyboard(handle: handleRecipientKey)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .task {
            await Task.yield()
            if focus == nil { focus = session.request.to.isEmpty ? .to : .body }
        }
        .task(id: session.sender?.id) {
            guard let accountID = session.sender?.id else { return }
            await recipientDirectory.refresh(for: accountID, authentication: authentication)
        }
        .onChange(of: focus) { _ in dismissSuggestions() }
        .onChange(of: session.fields.senderID) { _ in dismissSuggestions() }
    }

    private var addressing: some View {
        VStack(spacing: 0) {
            row("From") {
                senderField
            }
            rule
            row("To") {
                addressField("To", text: $session.fields.to, field: .to)
                if !session.hasCopyAddresses {
                    Button(showCopies ? "Hide Cc/Bcc" : "Cc/Bcc") {
                        showCopies.toggle()
                        if showCopies { focus = .cc }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .font(.callout.weight(.medium))
                    .help(showCopies ? "Hide the optional copy fields" : "Show Cc and Bcc")
                }
            }
            .zIndex(focus == .to ? 1 : 0)
            if showCopies || session.hasCopyAddresses {
                rule
                row("Cc") { addressField("Cc", text: $session.fields.cc, field: .cc) }
                    .zIndex(focus == .cc ? 1 : 0)
                rule
                row("Bcc") { addressField("Bcc", text: $session.fields.bcc, field: .bcc) }
                    .zIndex(focus == .bcc ? 1 : 0)
            }
            rule
            row("Subject") {
                if session.request.reply != nil {
                    Text(session.fields.subject.isEmpty ? "No subject" : session.fields.subject)
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .accessibilityLabel("Subject")
                        .accessibilityValue(session.fields.subject)
                } else {
                    TextField("Subject", text: $session.fields.subject)
                        .textFieldStyle(.plain)
                        .focused($focus, equals: .subject)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 9)
        .padding(.bottom, 6)
        .disabled(session.operation != nil)
    }

    private var senderField: some View {
        HStack(spacing: 7) {
            if let color = senderColor {
                Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
            }
            if session.request.isSample || session.senderLocked {
                let sender = session.request.isSample ? Mailbox.sampleAddress :
                    session.sender?.email ?? session.request.account?.email ?? "Account unavailable"
                Text(sender)
                    .textSelection(.enabled)
                    .accessibilityLabel("From")
                    .accessibilityValue(sender)
            } else {
                Picker("From", selection: $session.fields.senderID) {
                    Text("Choose Gmail account").tag(nil as String?)
                    ForEach(authentication.accounts) { account in
                        Text(account.email).tag(Optional(account.id))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .accessibilityLabel("From")
            }
        }
    }

    private var senderColor: Color? {
        if session.request.isSample { return accent }
        guard let sender = session.sender else { return nil }
        return accountColors.swatch(for: sender.id, among: authentication.accounts).color
    }

    private var editor: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $session.fields.message)
                .scrollContentBackground(.hidden)
                .font(.system(size: 14))
                .focused($focus, equals: .body)
                .accessibilityLabel("Message body")
                .disabled(session.operation != nil)
            if session.fields.message.isEmpty {
                Text("Write your message")
                    .font(.system(size: 14))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 5)
                    .padding(.top, 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 17)
        .frame(maxWidth: .infinity, minHeight: 195, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var actions: some View {
        HStack(spacing: 12) {
            if let operation = session.operation {
                ProgressView().controlSize(.small)
                Text(operation.label).foregroundStyle(.secondary)
            } else if let problem = session.problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if session.savedInGmail && !session.isDirty {
                Label("Draft saved in Gmail", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            } else if session.request.isSample {
                Label("Sample message · Send and Save Draft are disabled", systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Save Draft") { session.submit(.save) }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!session.canSave)
            Button { session.submit(.send) } label: {
                Label("Send", systemImage: "paperplane.fill")
                    .padding(.horizontal, 9)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!session.canSend)
        }
        .font(.callout)
        .controlSize(.large)
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }

    private var rule: some View {
        Rectangle()
            .fill(divider)
            .frame(height: 1)
            .accessibilityHidden(true)
    }

    private func row<Content: View>(_ name: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(name)
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 55, alignment: .leading)
                .accessibilityHidden(true)
            content()
            Spacer(minLength: 0)
        }
        .frame(minHeight: 35)
    }

    private func addressField(_ title: String, text: Binding<String>, field: Field) -> some View {
        TextField(title, text: Binding(
            get: { text.wrappedValue },
            set: { value in
                let previous = text.wrappedValue
                guard value != previous else { return }
                text.wrappedValue = value
                updateCompletion(for: field, previous: previous, value: value)
            }
        ))
            .textFieldStyle(.plain)
            .focused($focus, equals: field)
            .help("Separate email addresses with commas or semicolons")
            .overlay(alignment: .topLeading) {
                if let completion = activeCompletion, completion.field == field {
                    let matches = suggestions(for: completion)
                    if !matches.isEmpty {
                        suggestionsPanel(matches, for: completion)
                            .offset(y: 25)
                    }
                }
            }
    }

    private var activeCompletion: Completion? {
        guard let completion, completion.field == focus, completion.accountID == session.directoryAccountID,
              let key = completion.field.recipientKey, completion.source == session.fields[keyPath: key],
              session.operation == nil else { return nil }
        return completion
    }

    private func suggestions(for completion: Completion) -> [RecipientSuggestion] {
        var otherAddresses = [session.fields.to, session.fields.cc, session.fields.bcc]
        let activeIndex: Int
        switch completion.field {
        case .to: activeIndex = 0
        case .cc: activeIndex = 1
        case .bcc: activeIndex = 2
        case .subject, .body: return []
        }
        let source = completion.source
        otherAddresses[activeIndex] = String(source[..<completion.token.lowerBound]) +
            String(source[completion.token.upperBound...])
        let excluding = Set(otherAddresses.flatMap(ComposeSession.recipientValues).map { $0.lowercased() })
        return Array(recipientDirectory.search(
            completion.query, accountID: completion.accountID, excluding: excluding
        ).prefix(5))
    }

    private func suggestionsPanel(_ matches: [RecipientSuggestion], for completion: Completion) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(matches) { suggestion in
                let highlighted = suggestion.email == highlightedEmail
                Button {
                    accept(suggestion, for: completion)
                } label: {
                    HStack(spacing: 8) {
                        if !suggestion.name.isEmpty, suggestion.name.caseInsensitiveCompare(suggestion.email) != .orderedSame {
                            Text(suggestion.name)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                        }
                        Text(suggestion.email)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 29)
                    .background(highlighted ? InboxTheme.selection : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(suggestion.email)
                .accessibilityLabel([suggestion.name, suggestion.email].filter { !$0.isEmpty }.joined(separator: ", "))
                .accessibilityAddTraits(highlighted ? .isSelected : [])
            }
        }
        .padding(4)
        .frame(width: 342)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8).strokeBorder(divider, lineWidth: 1).allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.17), radius: 12, y: 5)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suggested recipients")
    }

    private func updateCompletion(for field: Field, previous: String, value: String) {
        dismissSuggestions()
        guard let accountID = session.directoryAccountID, focus == field else { return }
        let edit = Self.editedPosition(previous: previous, value: value)
        let start = value[..<edit].lastIndex(where: ComposeSession.isRecipientSeparator)
            .map { value.index(after: $0) } ?? value.startIndex
        let end = value[edit...].firstIndex(where: ComposeSession.isRecipientSeparator) ?? value.endIndex
        let proposed = Completion(field: field, accountID: accountID, source: value, token: start..<end)
        if !proposed.query.isEmpty { completion = proposed }
    }

    private static func editedPosition(previous: String, value: String) -> String.Index {
        var oldStart = previous.startIndex
        var newStart = value.startIndex
        while oldStart != previous.endIndex, newStart != value.endIndex, previous[oldStart] == value[newStart] {
            previous.formIndex(after: &oldStart)
            value.formIndex(after: &newStart)
        }
        var oldEnd = previous.endIndex
        var newEnd = value.endIndex
        while oldEnd != oldStart, newEnd != newStart {
            let priorOld = previous.index(before: oldEnd)
            let priorNew = value.index(before: newEnd)
            guard previous[priorOld] == value[priorNew] else { break }
            oldEnd = priorOld
            newEnd = priorNew
        }
        return newEnd
    }

    private func accept(_ suggestion: RecipientSuggestion, for completion: Completion) {
        guard session.operation == nil, session.directoryAccountID == completion.accountID,
              let key = completion.field.recipientKey, session.fields[keyPath: key] == completion.source else { return }
        let source = completion.source
        let prefix = String(source[..<completion.token.lowerBound])
        let leadingSpace = source[completion.token].prefix(while: \.isWhitespace)
        let suffix = source[completion.token.upperBound...]
        let entry = prefix + leadingSpace + suggestion.email
        let separator = prefix.last(where: ComposeSession.isRecipientSeparator) ?? ","
        let text = suffix.isEmpty ? entry + String(separator) + " " : entry + suffix
        let caret = suffix.isEmpty ? text.utf16.count : entry.utf16.count
        let editor = NSApp.keyWindow?.firstResponder as? NSTextView
        dismissSuggestions()
        session.fields[keyPath: key] = text
        focus = completion.field
        DispatchQueue.main.async { [weak editor] in
            guard let editor, editor.isFieldEditor, editor.string == text else { return }
            editor.setSelectedRange(NSRange(location: caret, length: 0))
        }
    }

    private func dismissSuggestions() {
        completion = nil
        highlightedEmail = nil
    }

    private func handleRecipientKey(_ key: RecipientKeyboard.Key) -> Bool {
        guard let completion = activeCompletion else { return false }
        let matches = suggestions(for: completion)
        guard !matches.isEmpty else { return false }
        let index = matches.firstIndex { $0.email == highlightedEmail }
        switch key {
        case .up:
            highlightedEmail = matches[index.map { max(0, $0 - 1) } ?? matches.count - 1].email
        case .down:
            highlightedEmail = matches[index.map { min(matches.count - 1, $0 + 1) } ?? 0].email
        case .enter:
            guard let index else { return false }
            accept(matches[index], for: completion)
        case .escape:
            dismissSuggestions()
        }
        return true
    }
}

private struct RecipientKeyboard: NSViewRepresentable {
    enum Key: Equatable {
        case up, down, enter, escape
    }

    let handle: (Key) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.start(in: view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.handle = handle
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
        coordinator.monitor = nil
    }

    @MainActor
    final class Coordinator {
        var handle: ((Key) -> Bool)?
        var monitor: Any?

        func start(in view: NSView) {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak view] event in
                guard let window = view?.window, event.window === window,
                      let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, !editor.hasMarkedText(),
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
                let key: Key
                switch event.keyCode {
                case 126: key = .up
                case 125: key = .down
                case 36, 76: key = .enter
                case 53: key = .escape
                default: return event
                }
                return self?.handle?(key) == true ? nil : event
            }
        }
    }
}

#endif
