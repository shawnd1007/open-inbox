import AppKit
import SwiftUI
import UniformTypeIdentifiers

private enum AccountScope: Hashable {
    case demo, unified, gmail(String)
}

private enum ConversationSelection: Hashable {
    case demo(String), gmail(GmailConversationID)
}

private struct SelectedConversations: Equatable {
    private(set) var current: ConversationSelection?
    private(set) var ids: Set<ConversationSelection> = []
    private var anchor: ConversationSelection?

    mutating func replace(with id: ConversationSelection?) {
        current = id
        anchor = id
        ids = id.map { [$0] } ?? []
    }

    mutating func selectAll(in order: [ConversationSelection]) {
        ids = Set(order)
        if current.map(ids.contains) != true { current = order.first }
        anchor = current
    }

    mutating func toggle(_ id: ConversationSelection, in order: [ConversationSelection]) {
        if ids.remove(id) != nil {
            retain(in: order)
        } else {
            ids.insert(id)
            current = id
            anchor = id
        }
    }

    mutating func extend(to id: ConversationSelection, in order: [ConversationSelection]) {
        guard let end = order.firstIndex(of: id) else { return }
        let start = anchor.flatMap { order.firstIndex(of: $0) } ?? end
        ids = Set(order[min(start, end)...max(start, end)])
        anchor = order[start]
        current = id
    }

    mutating func retain(in order: [ConversationSelection]) {
        ids.formIntersection(order)
        if current.map(ids.contains) != true { current = order.first(where: ids.contains) }
        if anchor.map(ids.contains) != true { anchor = current }
    }
}

private struct LabelSelection: Hashable {
    let accountID: String?
    let id: String
}

private struct LabelDeletion {
    let account: GoogleAccount
    let label: GmailLabel
}

private struct OpenConversation {
    let id: GmailConversationID
    let thread: GmailThread
}

private struct RefreshRequest: Hashable {
    let gmail: GmailRequest?
    let revision: Int
}

private enum ConversationActionError: LocalizedError {
    case updateInProgress
    case bulkFailed(String)

    var errorDescription: String? {
        switch self {
        case .updateInProgress: "Wait for the current change to finish, then try again."
        case let .bulkFailed(message): message
        }
    }
}

struct MailboxWindow: View {
    @ObservedObject var authentication: GoogleOAuth
    @ObservedObject var notifications: GmailNotifications
    @ObservedObject var accountColors: AccountColors
    let composeWindows: ComposeWindowManager
    @Binding var showingShortcuts: Bool
    @AppStorage(ComposeDefaults.key) private var defaultSender = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var gmail = GmailMailbox()
    @StateObject private var sampleRecipients = RecipientDirectory()
    @State private var demo = Mailbox.demo
    @State private var scope: AccountScope = .demo
    @State private var section: MailSection = .inbox
    @State private var category: MailCategory?
    @State private var selectedLabel: LabelSelection?
    @State private var mailboxSelection = SelectedConversations()
    @State private var keyboardScrollTarget: ConversationSelection?
    @State private var openedConversation: OpenConversation?
    @State private var searchText = ""
    @State private var submittedQuery = ""
    @State private var revision = 0
    @State private var importingClient = false
    @State private var enteringClient = false
    @State private var signInTask: Task<Void, Never>?
    @State private var accountToRemove: GoogleAccount?
    @State private var alertText = ""
    @State private var hasAlert = false
    @State private var didInitialize = false
    @State private var labelSelection: ThreadLabelSelection?
    @State private var labelEditor: LabelEditRequest?
    @State private var labelToDelete: LabelDeletion?
    @State private var choosingLabelAccount = false
    @State private var loadingLabelPicker = false
    @State private var applyingBulk = false
    @State private var pendingConversations: Set<GmailConversationID> = []
    @State private var revealedSwipe: ConversationSwipeReveal<ConversationSelection>?
    @FocusState private var searchFocused: Bool

    private let accent = InboxTheme.accent

    private var selection: ConversationSelection? {
        get { mailboxSelection.current }
        nonmutating set { mailboxSelection.replace(with: newValue) }
    }

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 180, idealWidth: 207, maxWidth: 243)
            VStack(spacing: 0) {
                header
                if let problem = authentication.storageError {
                    HStack(spacing: 0) {
                        status(problem, icon: "key")
                        Button("Retry") {
                            authentication.reloadStoredAccounts()
                            if scope == .demo, !authentication.accounts.isEmpty {
                                selectScope(.unified)
                            } else {
                                revision += 1
                            }
                        }
                            .padding(.trailing, 13)
                    }
                }
                if gmail.isShowing(liveRequest) {
                    ForEach(gmail.errors, id: \.self) { problem in
                        status(problem, icon: "exclamationmark.circle")
                    }
                }
                horizontalDivider
                HSplitView {
                    conversationList
                        .frame(minWidth: 278, idealWidth: 335, maxWidth: 377)
                    reader
                        .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 656, maxWidth: .infinity, maxHeight: .infinity)
            .background(InboxTheme.chromeBackground)
        }
        .tint(accent)
        .background { MailboxKeyboardMonitor(perform: runKeyboardShortcut) }
        .onAppear {
            guard !didInitialize else { return }
            didInitialize = true
            if authentication.accounts.isEmpty {
                selection = demoRows.first.map { .demo($0.id) }
            } else {
                selectScope(.unified)
            }
        }
        .task(id: RefreshRequest(gmail: liveRequest, revision: revision)) {
            if let request = liveRequest {
                await gmail.reload(request, with: authentication)
            } else {
                gmail.reset()
            }
        }
        .task(id: notifications.inboxChange?.id) {
            guard let change = notifications.inboxChange, let request = liveRequest else { return }
            await gmail.refreshNewMail(for: request, in: change.accountIDs, with: authentication)
        }
        .onChange(of: selection) { current in
            revealedSwipe = nil
            if let openedConversation, current != .gmail(openedConversation.id) {
                self.openedConversation = nil
            }
        }
        .fileImporter(isPresented: $importingClient, allowedContentTypes: [.json]) { result in
            importClient(result)
        }
        .sheet(isPresented: $enteringClient) { DesktopClientSheet(connect: startSignIn) }
        .sheet(item: $labelSelection) { ThreadLabelSheet(data: $0) }
        .sheet(item: $labelEditor) { LabelDetailsSheet(request: $0) }
        .sheet(isPresented: $showingShortcuts) { KeyboardShortcutsView() }
        .alert("Open Inbox", isPresented: $hasAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertText)
        }
        .confirmationDialog(
            "Remove Gmail account?",
            isPresented: Binding(get: { accountToRemove != nil }, set: { if !$0 { accountToRemove = nil } }),
            titleVisibility: .visible,
            presenting: accountToRemove
        ) { account in
            Button("Remove \(account.email)", role: .destructive) { remove(account) }
        } message: { _ in
            Text("This removes the saved sign-in from Open Inbox on this Mac.")
        }
        .confirmationDialog(
            "Delete Gmail label?",
            isPresented: Binding(get: { labelToDelete != nil }, set: { if !$0 { labelToDelete = nil } }),
            titleVisibility: .visible,
            presenting: labelToDelete
        ) { target in
            Button("Delete \(target.label.name)", role: .destructive) { deleteLabel(target) }
        } message: { _ in
            Text("Gmail will remove this label from every message in the account that uses it.")
        }
        .confirmationDialog("Choose an account for the new label", isPresented: $choosingLabelAccount) {
            ForEach(authentication.accounts) { account in
                Button(account.email) { newLabel(account: account) }
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                if let icon = InboxTheme.icon {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 36, height: 36)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "tray.full.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 36, height: 36)
                        .accessibilityHidden(true)
                }
                Text("Open Inbox")
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 13)
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    VStack(alignment: .leading, spacing: 2) {
                        sectionCaption("Accounts")
                        if !authentication.accounts.isEmpty {
                            navigationRow("Unified Inbox", icon: "rectangle.stack", selected: scope == .unified) {
                                selectScope(.unified)
                            }
                        }
                        ForEach(authentication.accounts) { account in
                            navigationRow(
                                account.email, icon: "at", selected: scope == .gmail(account.id),
                                color: accountColor(for: account)
                            ) {
                                selectScope(.gmail(account.id))
                            }
                            .help(account.email)
                            .contextMenu {
                                Button("Reconnect…") { reconnect(account) }
                                    .disabled(signInTask != nil)
                                Button("Remove Account…") { accountToRemove = account }
                            }
                        }
                        navigationRow("Sample Mailbox", icon: "envelope", selected: scope == .demo) {
                            selectScope(.demo)
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        sectionCaption("Mailboxes")
                        ForEach(sections) { entry in
                            navigationRow(
                                entry.title, icon: entry.icon, selected: labelID == nil && section == entry,
                                color: entry.sidebarColor
                            ) {
                                section = entry
                                selectedLabel = nil
                                resetNavigation()
                            }
                        }
                    }
                    labelNavigation
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 13)
            }
            horizontalDivider
            VStack(alignment: .leading, spacing: 10) {
                if signInTask != nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Waiting for Google")
                            .font(.caption)
                        Spacer()
                        Button("Cancel") { signInTask?.cancel() }
                            .controlSize(.small)
                    }
                } else {
                    Menu {
                        Button("Import Desktop Client JSON…") { importingClient = true }
                        Button("Enter Client Details…") { enteringClient = true }
                    } label: {
                        Label("Add Gmail", systemImage: "plus.circle")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                    .accessibilityLabel("Add Gmail")
                    .help("Connect a Gmail account using your Google Desktop OAuth client")
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
        }
        .background(InboxTheme.sidebarBackground)
    }

    @ViewBuilder
    private var labelNavigation: some View {
        if scope == .demo {
            VStack(alignment: .leading, spacing: 3) {
                labelGroupHeader("Labels") { newLabel() }
                ForEach(sidebarLabels) { label in
                    navigationRow(
                        label.title, icon: "tag", selected: labelID == label.id, color: label.color,
                        unread: demo.threads.filter { $0.isUnread && !$0.isTrashed && $0.labelIDs.contains(label.id) }.count
                    ) {
                        selectLabel(label.id, account: nil)
                    }
                }
            }
        } else if let selectedAccount {
            accountLabelGroup(selectedAccount, title: "Labels")
        } else if scope == .unified {
            VStack(alignment: .leading, spacing: 8) {
                sectionCaption("Labels")
                ForEach(authentication.accounts) { account in
                    accountLabelGroup(account, title: account.email)
                }
            }
        }
    }

    private func labelGroupHeader(_ title: String, color: Color? = nil, add: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            if let color {
                Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
            }
            sectionCaption(title)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(title)
            Spacer(minLength: 4)
            Button(action: add) { Image(systemName: "plus") }
                .buttonStyle(.borderless)
                .help("New label")
                .accessibilityLabel("New Label")
        }
        .padding(.trailing, 8)
    }

    private func accountLabelGroup(_ account: GoogleAccount, title: String) -> some View {
        let all = userLabels(for: account)
        let visible = all.filter(isVisibleInSidebar)
        let hidden = all.filter { !isVisibleInSidebar($0) }
        return VStack(alignment: .leading, spacing: 3) {
            labelGroupHeader(title, color: scope == .unified ? accountColor(for: account) : nil) {
                newLabel(account: account)
            }
            ForEach(visible) { label in
                liveLabelRow(label, for: account, among: all)
            }
            if !hidden.isEmpty {
                DisclosureGroup("More Labels") {
                    ForEach(hidden) { label in
                        liveLabelRow(label, for: account, among: all)
                    }
                }
                .padding(.leading, 8)
                .font(.callout)
            }
        }
    }

    private func liveLabelRow(_ label: GmailLabel, for account: GoogleAccount, among labels: [GmailLabel]) -> some View {
        let ancestors = labels.filter { label.name.hasPrefix($0.name + "/") }
        let display = DisplayLabel(label, fallbackColor: accountColor(for: account))
        let title = ancestors.isEmpty ? display.title : String(display.title.split(separator: "/").last ?? "")
        let active = selectedLabel == LabelSelection(accountID: account.id, id: label.id)
        return navigationRow(
            title, icon: "tag.fill", selected: active, color: display.color,
            unread: label.threadsUnread ?? label.messagesUnread, iconOutline: "tag"
        ) {
            selectLabel(label.id, account: account)
        }
        .padding(.leading, CGFloat(min(ancestors.count, 4)) * 8)
        .help(label.name)
        .contextMenu {
            Button("Edit Label…") { editLabel(label, for: account) }
            Button("New Nested Label…") { newLabel(account: account, parent: label.name) }
            Divider()
            Button("Delete Label…", role: .destructive) {
                labelToDelete = LabelDeletion(account: account, label: label)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(mailboxTitle)
                        .font(.system(size: 23, weight: .semibold))
                        .lineLimit(1)
                    Text(scopeName)
                        .font(.callout)
                        .foregroundStyle((currentLabelAccount ?? selectedAccount).map { accountColor(for: $0) } ?? .secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 10)
                Button(action: composeNewMessage) {
                    Label("Compose", systemImage: "square.and.pencil")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 7)
                        .frame(minHeight: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(accent)
                .keyboardShortcut("n", modifiers: .command)
                if liveRequest != nil {
                    Button {
                        revision += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(gmail.loading)
                    .help("Refresh mailbox")
                    .accessibilityLabel("Refresh mailbox")
                }
                searchField
            }
            if section == .inbox, labelID == nil, submittedQuery.isEmpty {
                HStack(spacing: 4) {
                    categoryButton(nil)
                    ForEach(MailCategory.allCases) { item in categoryButton(item) }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Inbox categories")
            }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 11)
        .background(InboxTheme.chromeBackground)
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Button { searchFocused = true } label: {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Focus Gmail search")
            TextField(scope == .demo ? "Search sample mail" : "Search Gmail", text: $searchText)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit { submitSearch() }
                .help("Try from:, subject:, is:unread, or has:attachment")
            if !searchText.isEmpty || !submittedQuery.isEmpty {
                Button {
                    searchText = ""
                    submitSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .frame(width: 235, height: 29)
        .background(InboxTheme.readerBackground, in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(searchFocused ? accent.opacity(0.7) : InboxTheme.divider, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var conversationList: some View {
        let rows = displayedConversations
        let nextPage = gmail.isShowing(liveRequest) && !gmail.nextPageTokens.isEmpty ? liveRequest : nil
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 1) {
                    if scope == .demo {
                        ForEach(demoRows) { thread in
                            demoRow(thread).id(ConversationSelection.demo(thread.id))
                        }
                    } else {
                        ForEach(visibleGmailRows) { row in
                            liveRow(row).id(ConversationSelection.gmail(row.id))
                        }
                        if let request = nextPage {
                            Button("Load More") {
                                Task { await gmail.loadMore(request, with: authentication) }
                            }
                            .disabled(gmail.loading)
                            .padding(.vertical, 13)
                        }
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 6)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: rows)
            }
            .onChange(of: keyboardScrollTarget) { target in
                if let target { proxy.scrollTo(target) }
                keyboardScrollTarget = nil
            }
        }
        .overlay {
            if rows.isEmpty && nextPage == nil {
                if gmail.loading && scope != .demo {
                    ProgressView("Loading conversations…").controlSize(.small)
                } else {
                    emptyState(
                        submittedQuery.isEmpty ? "No conversations" : "No results",
                        icon: submittedQuery.isEmpty ? "tray" : "magnifyingglass",
                        message: submittedQuery.isEmpty ? "Messages in this mailbox will appear here." : "Try a different Gmail search."
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(InboxTheme.readerBackground)
        .accessibilityLabel("Conversation list")
    }

    private var reader: some View {
        VStack(spacing: 0) {
            ConversationToolbar(state: toolbarState, busy: selectedConversationIsBusy, perform: runToolbarCommand)
            horizontalDivider
            readerContent
        }
        .background(InboxTheme.readerBackground)
    }

    private var horizontalDivider: some View {
        Rectangle()
            .fill(InboxTheme.divider)
            .frame(height: 1)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var readerContent: some View {
        if applyingBulk {
            ProgressView("Updating conversations…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if selectedCount > 1 {
            emptyState("\(selectedCount) conversations selected", icon: "rectangle.stack", message: "")
        } else if let thread = selectedDemoThread() {
            demoReader(thread).id(thread.id)
        } else if scope != .demo, case let .gmail(id) = selection,
                  let row = visibleGmailRows.first(where: { $0.id == id }) {
            GmailReader(
                row: row, accountColor: accountColor(for: row.account), labels: labels(for: row),
                mailbox: gmail, authentication: authentication
            ) { thread in
                if selection == .gmail(row.id) {
                    openedConversation = OpenConversation(id: row.id, thread: thread)
                }
            }
            .id(id)
        } else {
            emptyState(
                "Select a conversation",
                icon: "envelope.open",
                message: "Choose a message from the list to read it here."
            )
        }
    }

    private var toolbarState: ConversationToolbarState? {
        let sampleThreads = selectedSampleThreads
        if !sampleThreads.isEmpty {
            return ConversationToolbarState(
                inInbox: sampleThreads.contains { $0.isInInbox && !$0.isTrashed },
                unread: sampleThreads.contains(where: \.isUnread), starred: sampleThreads.allSatisfy(\.isStarred),
                inTrash: sampleThreads.allSatisfy(\.isTrashed), canLabel: true, canReply: false, canEditDraft: false
            )
        }
        let rows = selectedGmailRows
        guard !rows.isEmpty else { return nil }
        let message = selectedGmailThread().flatMap { openThread(for: $0)?.messages.last }
        let draft = message?.labelIDs.contains("DRAFT") == true
        return ConversationToolbarState(
            inInbox: rows.contains(where: inInbox), unread: rows.contains(where: \.isUnread),
            starred: rows.allSatisfy(\.isStarred), inTrash: rows.allSatisfy(inTrash),
            canLabel: Set(rows.map(\.account.id)).count == 1,
            canReply: message != nil && !draft, canEditDraft: draft
        )
    }

    private func runToolbarCommand(_ command: ConversationCommand) {
        guard let state = toolbarState, !selectedConversationIsBusy else { return }
        revealedSwipe = nil
        switch command {
        case .archive: performSelectedAction(state.inInbox ? .archive : .moveToInbox)
        case .trash: performSelectedAction(state.inTrash ? .restore : .trash)
        case .read: performSelectedAction(state.unread ? .markRead : .markUnread)
        case .move: showLabels(isMove: true)
        case .labels: showLabels()
        case .star: performSelectedAction(.star(!state.starred))
        case .reply, .replyAll, .forward, .editDraft:
            guard let row = selectedGmailThread(), let thread = openThread(for: row),
                  let latest = thread.messages.last else { return }
            compose(command, thread: thread, message: latest, from: row.account)
        }
    }

    private func runKeyboardShortcut(_ shortcut: MailboxShortcut) -> Bool {
        guard !hasAlert, !choosingLabelAccount, !searchFocused else { return false }
        switch shortcut {
        case .selectAll:
            let order = displayedConversations
            guard !order.isEmpty else { return false }
            revealedSwipe = nil
            mailboxSelection.selectAll(in: order)
        case .deselect:
            guard selection != nil || revealedSwipe != nil else { return false }
            revealedSwipe = nil
            selection = nil
        case .previous, .next, .extendPrevious, .extendNext:
            return navigateConversation(shortcut)
        case .archive, .trash, .markRead, .markUnread, .move, .labels, .star, .reply, .replyAll, .forward:
            return runMessageShortcut(shortcut)
        case .search:
            searchFocused = true
        case .refresh:
            guard liveRequest != nil else { return false }
            revision += 1
        case .newLabel:
            if scope == .demo { newLabel() }
            else if let account = currentLabelAccount ?? selectedAccount ??
                (authentication.accounts.count == 1 ? authentication.accounts.first : nil) {
                newLabel(account: account)
            } else if !authentication.accounts.isEmpty {
                choosingLabelAccount = true
            } else {
                return false
            }
        case .help:
            showingShortcuts = true
        }
        return true
    }

    private func runMessageShortcut(_ shortcut: MailboxShortcut) -> Bool {
        guard let state = toolbarState, !selectedConversationIsBusy else { return false }
        switch shortcut {
        case .archive where state.inInbox: performSelectedAction(.archive)
        case .trash where !state.inTrash: performSelectedAction(.trash)
        case .markRead: performSelectedAction(.markRead)
        case .markUnread: performSelectedAction(.markUnread)
        case .move where state.canLabel && !state.inTrash: showLabels(isMove: true)
        case .labels where state.canLabel: showLabels()
        case .star: performSelectedAction(.star(!state.starred))
        case .reply where state.canReply: runToolbarCommand(.reply)
        case .replyAll where state.canReply: runToolbarCommand(.replyAll)
        case .forward where state.canReply: runToolbarCommand(.forward)
        default: return false
        }
        return true
    }

    private func navigateConversation(_ shortcut: MailboxShortcut) -> Bool {
        let order = displayedConversations
        guard !order.isEmpty else { return false }
        let backwards = shortcut == .previous || shortcut == .extendPrevious
        let extend = shortcut == .extendPrevious || shortcut == .extendNext
        let index = selection.flatMap { order.firstIndex(of: $0) }
        let targetIndex = index.map { max(0, min(order.count - 1, $0 + (backwards ? -1 : 1))) } ??
            (backwards ? order.count - 1 : 0)
        let target = order[targetIndex]
        if extend { mailboxSelection.extend(to: target, in: order) }
        else { selection = target }
        keyboardScrollTarget = target
        return true
    }

    private func selectConversation(_ id: ConversationSelection) {
        revealedSwipe = nil
        searchFocused = false
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.shift) {
            mailboxSelection.extend(to: id, in: displayedConversations)
        } else if flags.contains(.command) {
            mailboxSelection.toggle(id, in: displayedConversations)
        } else {
            selection = id
            if case let .demo(threadID) = id { demo.markRead(threadID) }
        }
    }

    private func openThread(for row: GmailConversation) -> GmailThread? {
        guard let openedConversation, openedConversation.id == row.id else { return nil }
        if let newest = row.metadata?.messages.last?.id,
           !openedConversation.thread.messages.contains(where: { $0.id == newest }) { return nil }
        return openedConversation.thread
    }

    private var visibleGmailRows: [GmailConversation] {
        gmail.isShowing(liveRequest) ? gmail.conversations : []
    }

    private var displayedConversations: [ConversationSelection] {
        scope == .demo ? demoRows.map { .demo($0.id) } : visibleGmailRows.map { .gmail($0.id) }
    }

    private var selectedSampleThreads: [MailThread] {
        if let thread = selectedDemoThread() { return [thread] }
        return demoRows.filter { mailboxSelection.ids.contains(.demo($0.id)) }
    }

    private var selectedGmailRows: [GmailConversation] {
        visibleGmailRows.filter { mailboxSelection.ids.contains(.gmail($0.id)) }
    }

    private var selectedCount: Int { scope == .demo ? selectedSampleThreads.count : selectedGmailRows.count }

    private func inInbox(_ row: GmailConversation) -> Bool {
        !inTrash(row) && (row.labelIDs.contains("INBOX") || liveRequest?.labelIDs.contains("INBOX") == true)
    }

    private func inTrash(_ row: GmailConversation) -> Bool {
        row.labelIDs.contains("TRASH") || liveRequest?.labelIDs.contains("TRASH") == true
    }

    private var selectedConversationIsBusy: Bool {
        applyingBulk || loadingLabelPicker || selectedGmailRows.contains { pendingConversations.contains($0.id) }
    }

    private var selectedAccount: GoogleAccount? {
        guard case let .gmail(id) = scope else { return nil }
        return authentication.accounts.first { $0.id == id }
    }

    private var labelID: String? { selectedLabel?.id }

    private var currentLabelAccount: GoogleAccount? {
        guard let id = selectedLabel?.accountID else { return nil }
        return authentication.accounts.first { $0.id == id }
    }

    private var sections: [MailSection] {
        scope == .demo ? MailSection.allCases : MailSection.allCases.filter { $0 != .archive }
    }

    private var scopeName: String {
        if let currentLabelAccount { return currentLabelAccount.email }
        return switch scope {
        case .demo: "Sample mailbox"
        case .unified: "Across \(authentication.accounts.count) Gmail \(authentication.accounts.count == 1 ? "account" : "accounts")"
        case .gmail(let id): authentication.accounts.first { $0.id == id }?.email ?? "Gmail"
        }
    }

    private var mailboxTitle: String {
        if !submittedQuery.isEmpty { return "Search results" }
        return sidebarLabels.first { $0.id == labelID }?.title ?? section.title
    }

    private var liveRequest: GmailRequest? {
        let accounts: [GoogleAccount]
        switch scope {
        case .demo: return nil
        case .unified:
            if let owner = selectedLabel?.accountID {
                accounts = authentication.accounts.filter { $0.id == owner }
            } else {
                accounts = authentication.accounts
            }
        case .gmail(let id): accounts = authentication.accounts.filter { $0.id == id }
        }

        let ids: [String]
        if let labelID {
            ids = [labelID]
        } else if !submittedQuery.isEmpty {
            ids = []
        } else {
            switch section {
            case .inbox:
                ids = ["INBOX"] + (category.map { [$0.gmailLabelID] } ?? [])
            case .sent: ids = ["SENT"]
            case .starred: ids = ["STARRED"]
            case .drafts: ids = ["DRAFT"]
            case .spam: ids = ["SPAM"]
            case .trash: ids = ["TRASH"]
            case .archive, .allMail: ids = []
            }
        }
        return GmailRequest(accounts: accounts, labelIDs: ids, query: submittedQuery)
    }

    private var sidebarLabels: [DisplayLabel] {
        switch scope {
        case .demo: return demo.labels.map(DisplayLabel.init)
        case .unified, .gmail:
            if let owner = currentLabelAccount ?? selectedAccount {
                let color = accountColor(for: owner)
                return userLabels(for: owner).map { DisplayLabel($0, fallbackColor: color) }
            }
            return []
        }
    }

    private var demoRows: [MailThread] {
        guard scope == .demo else { return [] }
        let categories = category.map { [$0] } ?? MailCategory.allCases
        var rows: [String: MailThread] = [:]
        for category in categories {
            for row in demo.threads(in: section, category: category, labelID: labelID, query: submittedQuery) {
                rows[row.id] = row
            }
        }
        return rows.values.sorted { $0.date > $1.date }
    }

    private func labels(for row: GmailConversation) -> [DisplayLabel] {
        let color = accountColor(for: row.account)
        return userLabels(for: row.account)
            .filter { $0.messageListVisibility != "hide" && row.labelIDs.contains($0.id) }
            .map { DisplayLabel($0, fallbackColor: color) }
    }

    private func accountColor(for account: GoogleAccount) -> Color {
        accountColors.swatch(for: account.id, among: authentication.accounts).color
    }

    private func userLabels(for account: GoogleAccount) -> [GmailLabel] {
        (gmail.labels[account.id] ?? []).filter { $0.type == "user" }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func isVisibleInSidebar(_ label: GmailLabel) -> Bool {
        switch label.labelListVisibility {
        case "labelHide": return false
        case "labelShowIfUnread": return (label.threadsUnread ?? label.messagesUnread ?? 0) > 0
        default: return true
        }
    }

    private func selectScope(_ newScope: AccountScope) {
        guard scope != newScope || selectedLabel != nil || section != .inbox || !submittedQuery.isEmpty else { return }
        scope = newScope
        section = .inbox
        selectedLabel = nil
        resetNavigation()
    }

    private func selectLabel(_ id: String, account: GoogleAccount?) {
        selectedLabel = LabelSelection(accountID: account?.id, id: id)
        resetNavigation()
    }

    private func resetNavigation() {
        revealedSwipe = nil
        selection = nil
        category = nil
        searchText = ""
        submittedQuery = ""
        if scope == .demo { selection = demoRows.first.map { .demo($0.id) } }
    }

    private func submitSearch() {
        revealedSwipe = nil
        selection = nil
        submittedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func importClient(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let configuration = try GoogleClientConfiguration.read(from: url)
            startSignIn(configuration)
        } catch {
            show(error)
        }
    }

    private func startSignIn(_ configuration: GoogleClientConfiguration) {
        guard signInTask == nil else { return }
        let previousIDs = Set(authentication.accounts.map(\.id))
        signInTask = Task {
            defer { signInTask = nil }
            do {
                try await authentication.signIn(configuration: configuration)
                let added = authentication.accounts.first { !previousIDs.contains($0.id) }
                if let added {
                    selectScope(.gmail(added.id))
                } else if scope == .demo {
                    selectScope(.unified)
                } else {
                    revision += 1
                }
            } catch {
                if !Task.isCancelled { show(error) }
            }
        }
    }

    private func reconnect(_ account: GoogleAccount) {
        guard signInTask == nil else { return }
        signInTask = Task {
            defer { signInTask = nil }
            do {
                try await authentication.reconnect(accountID: account.id)
                revision += 1
            } catch {
                if !Task.isCancelled { show(error) }
            }
        }
    }

    private func remove(_ account: GoogleAccount) {
        do {
            try authentication.removeAccount(account.id)
            gmail.forgetAccount(account.id)
            if authentication.accounts.isEmpty {
                selectScope(.demo)
            } else if scope == .gmail(account.id) || selectedLabel?.accountID == account.id {
                selectScope(.unified)
            } else {
                selection = nil
            }
        } catch {
            show(error)
        }
    }

    private func selectedDemoThread() -> MailThread? {
        guard scope == .demo, mailboxSelection.ids.count == 1, case let .demo(id) = selection else { return nil }
        return demo.threads.first { $0.id == id }
    }

    private func selectedGmailThread() -> GmailConversation? {
        guard mailboxSelection.ids.count == 1, case let .gmail(id) = selection else { return nil }
        return visibleGmailRows.first { $0.id == id }
    }

    private func showLabels(isMove: Bool = false) {
        revealedSwipe = nil
        if selectedCount > 1 {
            showBulkLabels(isMove: isMove)
            return
        }
        if let thread = selectedDemoThread() {
            var options = sidebarLabels
            let source = labelID
            if isMove {
                options.removeAll { $0.id == source }
                options.insert(inboxDestination, at: 0)
            }
            labelSelection = ThreadLabelSelection(
                labels: options, subject: thread.subject,
                initial: Dictionary(uniqueKeysWithValues: thread.labelIDs.map { ($0, .all) }),
                isMove: isMove
            ) { add, remove in
                let previousOrder = displayedConversations
                if isMove, let target = add.first {
                    if target == "INBOX" {
                        demo.moveToInbox(thread.id)
                    } else {
                        demo.archive(thread.id)
                        demo.setLabels(on: thread.id, add: [target], remove: [])
                    }
                    if let source, source != target { demo.setLabels(on: thread.id, add: [], remove: [source]) }
                } else {
                    demo.setLabels(on: thread.id, add: add, remove: remove)
                }
                selectNeighborIfRemoved(.demo(thread.id), from: previousOrder)
            }
        } else if let row = selectedGmailThread() {
            guard !pendingConversations.contains(row.id), !loadingLabelPicker else { return }
            loadingLabelPicker = true
            Task {
                defer { loadingLabelPicker = false }
                do {
                    let metadata: GmailThread
                    if let available = row.metadata { metadata = available }
                    else { metadata = try await gmail.open(row, with: authentication) }
                    guard selection == .gmail(row.id), !pendingConversations.contains(row.id) else { return }
                    let source = selectedLabel?.accountID == row.account.id ? labelID : nil
                    let color = accountColor(for: row.account)
                    var options = userLabels(for: row.account).map { DisplayLabel($0, fallbackColor: color) }
                    if isMove {
                        options.removeAll { $0.id == source }
                        options.insert(inboxDestination, at: 0)
                    }
                    var membership: [String: LabelMembership] = [:]
                    let currentIDs = Set(metadata.messages.flatMap(\.labelIDs))
                    for label in options {
                        let matches = metadata.messages.filter { $0.labelIDs.contains(label.id) }.count
                        if matches > 0 { membership[label.id] = matches == metadata.messages.count ? .all : .partial }
                    }
                    labelSelection = ThreadLabelSelection(
                        labels: options, subject: row.subject, initial: membership, isMove: isMove
                    ) { add, remove in
                        let removed: [String]
                        if isMove, let target = add.first {
                            let candidates = [source, target == "INBOX" ? nil : "INBOX"].compactMap { $0 }
                            removed = candidates.filter { $0 != target && currentIDs.contains($0) }
                        } else {
                            removed = remove
                        }
                        try await updateLiveRow(row) {
                            try await gmail.changeLabels(on: row, add: add, remove: removed, with: authentication)
                        }
                    }
                } catch {
                    show(error)
                }
            }
        }
    }

    private var inboxDestination: DisplayLabel {
        DisplayLabel(id: "INBOX", title: "Inbox", color: accent)
    }

    private func showBulkLabels(isMove: Bool) {
        guard !selectedConversationIsBusy else { return }
        let sampleThreads = selectedSampleThreads
        let rows = selectedGmailRows
        let account = rows.first?.account
        guard !sampleThreads.isEmpty || (account != nil && rows.allSatisfy { $0.account.id == account?.id }) else {
            return
        }

        var options = sidebarLabels
        if let account {
            let color = accountColor(for: account)
            options = userLabels(for: account).map { DisplayLabel($0, fallbackColor: color) }
        }
        let source = labelID
        if isMove {
            options.removeAll { $0.id == source }
            options.insert(inboxDestination, at: 0)
        }
        let labelSets = sampleThreads.map(\.labelIDs) + rows.flatMap { row in
            row.metadata?.messages.map { Set($0.labelIDs) } ?? [row.labelIDs]
        }
        let initial = Dictionary(uniqueKeysWithValues: options.compactMap { label -> (String, LabelMembership)? in
            let count = labelSets.filter { $0.contains(label.id) }.count
            guard count > 0 else { return nil }
            return (label.id, count == labelSets.count ? .all : .partial)
        })
        let title = "\(sampleThreads.count + rows.count) conversations"
        labelSelection = ThreadLabelSelection(labels: options, subject: title, initial: initial, isMove: isMove) { add, remove in
            let removed: [String]
            if isMove, let target = add.first {
                removed = [source, target == "INBOX" ? nil : "INBOX"].compactMap { $0 }.filter { $0 != target }
            } else {
                removed = remove
            }
            let action = GmailMailbox.BulkAction.labels(add: add, remove: removed)
            if sampleThreads.isEmpty { try await updateLiveRows(rows, performing: action) }
            else { updateSampleThreads(sampleThreads, performing: action) }
        }
    }

    private func performSelectedAction(_ action: GmailMailbox.BulkAction) {
        revealedSwipe = nil
        if scope == .demo {
            updateSampleThreads(selectedSampleThreads, performing: action)
            return
        }
        let rows = selectedGmailRows.filter { row in
            switch action {
            case .archive: inInbox(row)
            case .moveToInbox: !inInbox(row) && !inTrash(row)
            case .trash: !inTrash(row)
            case .restore: inTrash(row)
            case .markRead: row.metadata == nil || row.isUnread
            case .markUnread, .star, .labels: true
            }
        }
        guard !rows.isEmpty else { return }
        Task {
            do { try await updateLiveRows(rows, performing: action) }
            catch { show(error) }
        }
    }

    private func updateSampleThreads(_ threads: [MailThread], performing action: GmailMailbox.BulkAction) {
        let order = displayedConversations
        let previous = mailboxSelection
        for thread in threads {
            switch action {
            case .archive: demo.archive(thread.id)
            case .moveToInbox: demo.moveToInbox(thread.id)
            case .trash: demo.setTrashed(true, on: thread.id)
            case .restore: demo.setTrashed(false, on: thread.id)
            case .markRead: demo.setUnread(false, on: thread.id)
            case .markUnread: demo.setUnread(true, on: thread.id)
            case let .star(enabled): demo.setStarred(enabled, on: thread.id)
            case let .labels(add, remove):
                if add.contains("INBOX") { demo.moveToInbox(thread.id) }
                if remove.contains("INBOX") { demo.archive(thread.id) }
                demo.setLabels(on: thread.id, add: add.filter { $0 != "INBOX" }, remove: remove.filter { $0 != "INBOX" })
            }
        }
        retainOrSelectNeighbor(previous, from: order)
    }

    private func updateLiveRows(_ rows: [GmailConversation], performing action: GmailMailbox.BulkAction) async throws {
        let targets = Set(rows.map(\.id))
        guard !applyingBulk, pendingConversations.isDisjoint(with: targets) else {
            throw ConversationActionError.updateInProgress
        }
        let request = liveRequest
        let order = displayedConversations
        let previous = mailboxSelection
        pendingConversations.formUnion(targets)
        applyingBulk = rows.count > 1
        defer {
            pendingConversations.subtract(targets)
            if rows.count > 1 { applyingBulk = false }
        }
        let result = await gmail.performBulk(action, on: rows, with: authentication)
        if request == liveRequest { retainOrSelectNeighbor(previous, from: order) }
        if let failure = result.failed.first {
            if rows.count == 1 { throw ConversationActionError.bulkFailed(failure.message) }
            throw ConversationActionError.bulkFailed(
                "Updated \(result.succeeded.count) of \(rows.count) conversations. \(failure.subject): \(failure.message)"
            )
        }
    }

    private func setSampleLabel(_ id: String, enabled: Bool, on thread: MailThread) {
        revealedSwipe = nil
        let previousOrder = displayedConversations
        switch id {
        case "STARRED": demo.setStarred(enabled, on: thread.id)
        case "UNREAD": demo.setUnread(enabled, on: thread.id)
        case "INBOX":
            if enabled { demo.moveToInbox(thread.id) }
            else { demo.archive(thread.id) }
        default: return
        }
        selectNeighborIfRemoved(.demo(thread.id), from: previousOrder)
    }

    private func setLiveLabel(_ id: String, enabled: Bool, on row: GmailConversation) {
        revealedSwipe = nil
        guard !pendingConversations.contains(row.id) else { return }
        Task {
            do {
                try await updateLiveRow(row) {
                    try await gmail.changeLabels(
                        on: row, add: enabled ? [id] : [], remove: enabled ? [] : [id], with: authentication
                    )
                }
            } catch ConversationActionError.updateInProgress {
                return
            } catch {
                show(error)
            }
        }
    }

    private func updateLiveRow(_ row: GmailConversation, change: () async throws -> Void) async throws {
        guard pendingConversations.insert(row.id).inserted else { throw ConversationActionError.updateInProgress }
        defer { pendingConversations.remove(row.id) }
        let previousOrder = displayedConversations
        let request = liveRequest
        try await change()
        if liveRequest == request { selectNeighborIfRemoved(.gmail(row.id), from: previousOrder) }
    }

    private func selectNeighborIfRemoved(_ removed: ConversationSelection, from order: [ConversationSelection]) {
        guard mailboxSelection.ids.contains(removed), !displayedConversations.contains(removed) else { return }
        retainOrSelectNeighbor(mailboxSelection, from: order)
    }

    private func retainOrSelectNeighbor(_ previous: SelectedConversations, from order: [ConversationSelection]) {
        guard mailboxSelection == previous else { return }
        let displayed = displayedConversations
        mailboxSelection.retain(in: displayed)
        guard selection == nil, let current = previous.current, let index = order.firstIndex(of: current) else { return }
        let remaining = Set(displayed)
        selection = order.dropFirst(index + 1).first(where: remaining.contains) ??
            order.prefix(index).reversed().first(where: remaining.contains) ?? displayed.first
    }

    private func newLabel(account: GoogleAccount? = nil, parent: String? = nil) {
        if scope == .demo {
            labelEditor = LabelEditRequest(title: "New Sample Label", name: "", label: nil) { name, _ in
                try demo.createLabel(name)
            }
        } else if let account {
            labelEditor = LabelEditRequest(
                title: parent == nil ? "New Gmail Label" : "New Nested Label",
                name: parent.map { $0 + "/" } ?? "", label: nil
            ) { name, _ in
                try await gmail.createLabel(name, for: account, with: authentication)
            }
        }
    }

    private func editLabel(_ label: GmailLabel, for account: GoogleAccount) {
        labelEditor = LabelEditRequest(title: "Edit Gmail Label", name: label.name, label: label) { name, style in
            guard name != label.name || style?.backgroundColor != nil ||
                style?.sidebarVisibility != nil || style?.messageVisibility != nil else { return }
            try await gmail.editLabel(
                label.id, for: account, name: name == label.name ? nil : name,
                style: style, with: authentication
            )
        }
    }

    private func deleteLabel(_ target: LabelDeletion) {
        let (account, label) = (target.account, target.label)
        Task {
            do {
                try await gmail.deleteLabel(label.id, for: account, with: authentication)
                if selectedLabel == LabelSelection(accountID: account.id, id: label.id) {
                    selectedLabel = nil
                    section = .inbox
                    resetNavigation()
                }
            } catch {
                show(error)
            }
        }
    }

    private func show(_ error: Error) {
        showMessage(error.localizedDescription)
    }

    private func showMessage(_ message: String) {
        alertText = message
        hasAlert = true
    }

    private func compose(
        _ command: ConversationCommand, thread: GmailThread, message: GmailMessage, from account: GoogleAccount
    ) {
        if command == .editDraft {
            guard message.isEditablePlainText,
                  emailAddresses(in: message.from).first?.caseInsensitiveCompare(account.email) == .orderedSame else {
                showMessage("Open this draft in Gmail to preserve its formatting, files, or sender address.")
                return
            }
            Task {
                do {
                    guard let id = try await gmail.draftID(for: message.id, account: account, with: authentication) else {
                        showMessage("Gmail could not find this draft. Refresh Drafts and try again.")
                        return
                    }
                    var draft = ComposeRequest(
                        account: account, to: emailAddresses(in: message.to).joined(separator: ", "),
                        cc: emailAddresses(in: message.cc).joined(separator: ", "),
                        bcc: emailAddresses(in: message.bcc).joined(separator: ", "),
                        subject: message.subject ?? "", body: message.plainText ?? "",
                        reply: message.inReplyTo.map {
                            GmailReplyReference(threadID: thread.id, messageID: $0, references: message.references)
                        },
                        draftID: id
                    )
                    draft.locksSender = true
                    openComposer(draft)
                } catch {
                    show(error)
                }
            }
            return
        }

        if command == .forward {
            let subject = message.subject ?? ""
            openComposer(ComposeRequest(
                account: account, subject: subject.hasPrefix("Fwd:") ? subject : "Fwd: \(subject)",
                body: "\n\nForwarded message\nFrom: \(message.from ?? "")\nSubject: \(subject)\n\n\(message.plainText ?? "")"
            ))
            return
        }

        guard let messageID = message.rfcMessageID else {
            showMessage("This message does not have the email header Gmail needs for a threaded reply.")
            return
        }
        let outgoing = message.labelIDs.contains("SENT")
        let to = emailAddresses(in: outgoing ? message.to : (message.replyTo ?? message.from))
            .filter { $0.caseInsensitiveCompare(account.email) != .orderedSame }
        let excluded = Set((to + [account.email]).map { $0.lowercased() })
        var seen = excluded
        let cc = command == .replyAll
            ? (emailAddresses(in: message.to) + emailAddresses(in: message.cc))
                .filter { seen.insert($0.lowercased()).inserted }
            : []
        var reply = ComposeRequest(
            account: account, to: to.joined(separator: ", "), cc: cc.joined(separator: ", "),
            subject: message.subject ?? "", reply: GmailReplyReference(
                threadID: thread.id, messageID: messageID, references: message.references
            )
        )
        reply.locksSender = true
        openComposer(reply)
    }

    private func openComposer(_ request: ComposeRequest) {
        composeWindows.open(
            request: request, authentication: authentication, accountColors: accountColors,
            recipientDirectory: gmail.recipientDirectory
        ) { revision += 1 }
    }

    private func composeNewMessage() {
        if scope == .demo {
            sampleRecipients.loadSample(demo)
            composeWindows.open(
                request: ComposeRequest(account: nil, isSample: true),
                authentication: authentication, accountColors: accountColors,
                recipientDirectory: sampleRecipients, onSave: {}
            )
            return
        }
        let preferred = authentication.accounts.first { ComposeDefaults.accountKey($0) == defaultSender }
        openComposer(ComposeRequest(account: preferred ?? currentLabelAccount ?? selectedAccount))
    }

    private func emailAddresses(in header: String?) -> [String] {
        guard let header else { return [] }
        let pattern = #"[A-Z0-9._%+\-']+@[A-Z0-9.\-]+\.[A-Z0-9]{2,}"#
        guard let parser = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        let matches = parser.matches(in: header, range: NSRange(header.startIndex..., in: header))
        return matches.compactMap { Range($0.range, in: header).map { String(header[$0]) } }
    }

    private func sectionCaption(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 9)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    private func navigationRow(
        _ title: String, icon: String, selected: Bool, color: Color? = nil,
        unread: Int? = nil, iconOutline: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .foregroundStyle(color ?? (selected ? accent : .secondary))
                    .overlay {
                        if let iconOutline {
                            Image(systemName: iconOutline).foregroundStyle(.primary.opacity(0.72))
                        }
                    }
                    .frame(width: 17)
                    .accessibilityHidden(true)
                Text(title)
                    .fontWeight(selected ? .semibold : .regular)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if let unread, unread > 0 {
                    Text(unread, format: .number)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("\(unread) unread")
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(iconOutline == nil ? (color ?? accent).opacity(0.15) : InboxTheme.selection)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func categoryButton(_ item: MailCategory?) -> some View {
        let isSelected = item == category
        let color = item?.color ?? accent
        return Button {
            revealedSwipe = nil
            category = item
            selection = nil
        } label: {
            Label {
                Text(item?.title ?? "All")
                    .foregroundStyle(isSelected ? .primary : .secondary)
            } icon: {
                Image(systemName: item?.icon ?? "line.3.horizontal")
                    .foregroundStyle(color)
            }
                .font(.callout.weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 9)
                .frame(minHeight: 26)
                .background(isSelected ? color.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func demoRow(_ thread: MailThread) -> some View {
        let id = ConversationSelection.demo(thread.id)
        let chosen = mailboxSelection.ids.contains(id)
        let markRead = readSwipeAction(unread: thread.isUnread) {
            setSampleLabel("UNREAD", enabled: !thread.isUnread, on: thread)
        }
        let archive = thread.isInInbox && !thread.isTrashed ? archiveSwipeAction {
            setSampleLabel("INBOX", enabled: false, on: thread)
        } : nil
        return ConversationSwipeView(id: id, revealed: $revealedSwipe, leading: markRead, trailing: archive) {
            Button {
                selectConversation(id)
            } label: {
                ConversationRow(
                    sender: thread.sender, subject: thread.subject, date: thread.date, snippet: thread.snippet,
                    account: nil, isUnread: thread.isUnread, isStarred: thread.isStarred,
                    hasAttachment: thread.hasAttachment,
                    count: thread.messages.count, labels: sidebarLabels.filter { thread.labelIDs.contains($0.id) },
                    selected: chosen
                )
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(chosen ? .isSelected : [])
            .contextMenu {
                Button(thread.isStarred ? "Remove Star" : "Star") {
                    setSampleLabel("STARRED", enabled: !thread.isStarred, on: thread)
                }
                Button(markRead.title, action: markRead.perform)
                if let archive { Button(archive.title, action: archive.perform) }
                else if !thread.isTrashed { Button("Move to Inbox") { setSampleLabel("INBOX", enabled: true, on: thread) } }
                Button(thread.isTrashed ? "Restore from Trash" : "Move to Trash") {
                    updateSampleThreads([thread], performing: thread.isTrashed ? .restore : .trash)
                }
            }
        }
        .transition(mailboxRowTransition)
    }

    private func liveRow(_ row: GmailConversation) -> some View {
        let id = ConversationSelection.gmail(row.id)
        let chosen = mailboxSelection.ids.contains(id)
        let busy = pendingConversations.contains(row.id) || (chosen && loadingLabelPicker)
        let markRead = readSwipeAction(unread: row.isUnread) {
            setLiveLabel("UNREAD", enabled: !row.isUnread, on: row)
        }
        let archive = inInbox(row) ? archiveSwipeAction {
            setLiveLabel("INBOX", enabled: false, on: row)
        } : nil
        return ConversationSwipeView(
            id: id, revealed: $revealedSwipe, leading: busy ? nil : markRead, trailing: busy ? nil : archive
        ) {
            Button {
                selectConversation(id)
            } label: {
                ConversationRow(
                    sender: row.sender, subject: row.subject, date: row.date, snippet: row.snippet,
                    account: scope == .unified ? row.account.email : nil,
                    accountColor: scope == .unified ? accountColor(for: row.account) : nil,
                    isUnread: row.isUnread, isStarred: row.isStarred,
                    hasAttachment: row.metadata?.messages.contains(where: \.hasAttachment) ?? false, count: row.count,
                    labels: labels(for: row), selected: chosen
                )
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(chosen ? .isSelected : [])
            .contextMenu {
                Button(markRead.title, action: markRead.perform).disabled(busy)
                if let archive { Button(archive.title, action: archive.perform).disabled(busy) }
                Button("Labels…") {
                    if !chosen { selection = id }
                    showLabels()
                }.disabled(busy)
                Button("Move…") {
                    if !chosen { selection = id }
                    showLabels(isMove: true)
                }.disabled(busy || inTrash(row))
            }
        }
        .transition(mailboxRowTransition)
    }

    private var mailboxRowTransition: AnyTransition {
        reduceMotion ? .identity : .asymmetric(insertion: .opacity, removal: .opacity.combined(with: .move(edge: .leading)))
    }

    private func readSwipeAction(unread: Bool, perform: @escaping () -> Void) -> ConversationSwipeAction {
        ConversationSwipeAction(
            title: unread ? "Mark as Read" : "Mark as Unread",
            systemImage: unread ? "envelope.open" : "envelope.badge", tint: accent, perform: perform
        )
    }

    private func archiveSwipeAction(perform: @escaping () -> Void) -> ConversationSwipeAction {
        ConversationSwipeAction(title: "Archive", systemImage: "archivebox", tint: accent, perform: perform)
    }

    private func demoReader(_ thread: MailThread) -> some View {
        ConversationReader(
            subject: thread.subject, account: "Sample Mailbox", accountColor: accent,
            labels: sidebarLabels.filter { thread.labelIDs.contains($0.id) },
            messages: thread.messages.map {
                ReaderMessage($0, hasAttachment: thread.hasAttachment && $0.id == thread.messages.last?.id)
            }
        )
    }

    private func status(_ message: String, icon: String) -> some View {
        Label(message, systemImage: icon)
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 17)
            .padding(.vertical, 9)
            .background(.orange.opacity(0.11))
    }
}

private extension MailCategory {
    var color: Color {
        switch self {
        case .primary: AccountSwatch.blue.color
        case .social: AccountSwatch.teal.color
        case .promotions: AccountSwatch.green.color
        case .updates: AccountSwatch.amber.color
        case .forums: AccountSwatch.purple.color
        }
    }

    var gmailLabelID: String {
        switch self {
        case .primary: "CATEGORY_PERSONAL"
        case .social: "CATEGORY_SOCIAL"
        case .promotions: "CATEGORY_PROMOTIONS"
        case .updates: "CATEGORY_UPDATES"
        case .forums: "CATEGORY_FORUMS"
        }
    }
}

private extension MailSection {
    var sidebarColor: Color? {
        switch self {
        case .inbox: InboxTheme.accent
        case .starred: InboxTheme.starred
        case .sent: AccountSwatch.green.color
        case .spam, .trash: InboxTheme.trash
        case .drafts, .archive, .allMail: nil
        }
    }
}
