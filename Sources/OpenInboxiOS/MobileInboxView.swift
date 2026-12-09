import SwiftUI

struct MobileInboxView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var authentication = GoogleOAuth()
    @StateObject private var mailbox = GmailMailbox()
    @AppStorage("OpenInbox.iOS.PreferSampleMailbox") private var preferSample = false
    @AppStorage("OpenInbox.iOS.SelectedAccount") private var selectedAccountID = ""

    @State private var sample = Mailbox.demo
    @State private var section: MailSection = .inbox
    @State private var category: MailCategory?
    @State private var selectedLabelID: String?
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    @State private var path: [MobileConversation] = []
    @State private var preferences: Preferences?
    @State private var compose: MobileInlineDraft?
    @State private var threadDrafts: [MobileConversation.ID: MobileInlineDraft] = [:]
    @State private var composeJump = 0
    @State private var labeling: MobileConversation?
    @State private var reload = 0
    @State private var error: String?

    private enum Preferences: String, Identifiable {
        case mailboxes, account
        var id: String { rawValue }
    }

    private struct LoadKey: Equatable {
        let request: GmailRequest?
        let revision: Int
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                inboxHeader
                messageList
            }
            .background(MobileTheme.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: MobileConversation.self) { item in
                MobileThreadView(
                    item: updated(item),
                    mailbox: mailbox,
                    authentication: authentication,
                    onAction: apply(_:to:),
                    composeDraft: Binding(
                        get: { threadDrafts[item.id] },
                        set: { threadDrafts[item.id] = $0 }
                    ),
                    onComposeComplete: { _ in reload += 1 }
                )
                .toolbar(.visible, for: .navigationBar)
            }
        }
        .sheet(item: $preferences) { selection in
            switch selection {
            case .mailboxes: mailboxes
            case .account: accountSettings
            }
        }
        .sheet(item: $labeling) { item in
            MobileLabelPicker(item: item, labels: labels(for: item)) { add, remove in
                try await setLabels(on: item, add: add, remove: remove)
            }
        }
        .alert("Mail couldn’t be updated", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .task(id: LoadKey(request: liveRequest, revision: reload)) {
            guard let request = liveRequest else { return }
            if !request.query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
            }
            guard !Task.isCancelled, liveRequest == request else { return }
            await mailbox.reload(request, with: authentication)
        }
        .onAppear {
            mailbox.recipientDirectory.loadSample(sample)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                if authentication.storageError != nil { authentication.reloadStoredAccounts() }
                if !isSample { reload += 1 }
            }
        }
    }

    private var selectedAccount: GoogleAccount? {
        authentication.accounts.first { $0.id == selectedAccountID }
    }

    private var liveAccounts: [GoogleAccount] {
        if preferSample { return [] }
        return selectedAccount.map { [$0] } ?? authentication.accounts
    }

    private var isSample: Bool { liveAccounts.isEmpty }
    private var isUnified: Bool { liveAccounts.count > 1 }
    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var currentLabel: MobileLabel? { labels.first { $0.id == selectedLabelID } }
    private var title: String {
        if let currentLabel { return currentLabel.name }
        return isUnified && section == .inbox ? "Unified Inbox" : section.title
    }

    private var mailboxCaption: String {
        if isSample { return "Sample Mailbox" }
        if isUnified { return "\(liveAccounts.count) Gmail accounts" }
        return liveAccounts.first?.email ?? "Gmail"
    }

    private var showsCategories: Bool { section == .inbox && selectedLabelID == nil && query.isEmpty }

    private var liveRequest: GmailRequest? {
        let accounts = liveAccounts
        guard !accounts.isEmpty else { return nil }
        if let selectedLabelID {
            return GmailRequest(accounts: accounts, labelIDs: [selectedLabelID], query: query)
        }
        if !query.isEmpty {
            return GmailRequest(accounts: accounts, labelIDs: [], query: query)
        }
        let ids: [String]
        let query: String
        switch section {
        case .inbox:
            ids = ["INBOX"] + (category.map { [$0.mobileGmailID] } ?? [])
            query = ""
        case .starred: (ids, query) = (["STARRED"], "")
        case .drafts: (ids, query) = (["DRAFT"], "")
        case .sent: (ids, query) = (["SENT"], "")
        case .spam: (ids, query) = (["SPAM"], "in:spam")
        case .trash: (ids, query) = (["TRASH"], "in:trash")
        case .archive: (ids, query) = ([], "-in:inbox -in:sent -in:drafts")
        case .allMail: (ids, query) = ([], "")
        }
        return GmailRequest(accounts: accounts, labelIDs: ids, query: query)
    }

    private var labels: [MobileLabel] {
        if !isSample {
            return isUnified ? [] : gmailLabels(for: liveAccounts[0])
        }
        return sampleLabels
    }

    private var sampleLabels: [MobileLabel] {
        return sample.labels.map { label in
            MobileLabel(
                id: label.id, name: label.name,
                color: MobileTheme.labelColor(label.color, name: label.name),
                unreadCount: sample.threads.filter { $0.labelIDs.contains(label.id) && $0.isUnread && !$0.isTrashed }.count
            )
        }
    }

    private func labels(for item: MobileConversation) -> [MobileLabel] {
        switch item {
        case .sample: sampleLabels
        case .gmail(let row): gmailLabels(for: row.account)
        }
    }

    private func gmailLabels(for account: GoogleAccount) -> [MobileLabel] {
        mailbox.labels[account.id, default: []]
            .filter { $0.type.caseInsensitiveCompare("user") == .orderedSame }
            .map {
                MobileLabel(
                    id: $0.id, name: $0.name,
                    color: MobileTheme.labelColor($0.color?.backgroundColor, name: $0.name),
                    unreadCount: $0.threadsUnread, visibleInRows: $0.messageListVisibility != "hide",
                    visibleInFolders: $0.labelListVisibility != "labelHide"
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var rows: [MobileConversation] {
        if !isSample {
            return mailbox.isShowing(liveRequest) ? mailbox.conversations.map(MobileConversation.gmail) : []
        }
        let categories = category.map { [$0] } ?? MailCategory.allCases
        var found: [String: MailThread] = [:]
        for filter in categories {
            for thread in sample.threads(in: section, category: filter, labelID: selectedLabelID, query: query) {
                found[thread.id] = thread
            }
        }
        return found.values.sorted {
            $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date
        }.map(MobileConversation.sample)
    }

    private var loading: Bool {
        !isSample && (!mailbox.isShowing(liveRequest) || mailbox.loading)
    }

    private var inboxHeader: some View {
        VStack(alignment: .leading, spacing: 13) {
            if compose == nil {
                inboxControls
                VStack(alignment: .leading, spacing: 3) {
                    Text(query.isEmpty ? title : "Search")
                        .font(.system(.largeTitle, design: .default, weight: .bold))
                        .tracking(-1.2)
                        .accessibilityAddTraits(.isHeader)
                    Label(mailboxCaption, systemImage: isSample || isUnified ? "tray" : "circle.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                searchField
                if showsCategories { categories }
            } else {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
            }
        }
        .padding(.horizontal, 19)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private var inboxControls: some View {
        HStack {
            Button {
                searchFocused = false
                preferences = .mailboxes
            } label: {
                Label("Mailboxes", systemImage: "rectangle.stack")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(MobileTheme.surface, in: Capsule())
                    .overlay { Capsule().strokeBorder(MobileTheme.border) }
            }
            .buttonStyle(.plain)
            .foregroundStyle(MobileTheme.accent)
            Spacer(minLength: 10)
            if authentication.accounts.isEmpty {
                Button {
                    searchFocused = false
                    preferences = .account
                } label: {
                    Label("Connect Gmail", systemImage: "person.crop.circle.badge.plus")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 7)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(MobileTheme.accent)
            } else {
                Button {
                    searchFocused = false
                    preferences = .account
                } label: {
                    if isUnified {
                        Image(systemName: "person.2.fill")
                            .frame(width: 44, height: 44)
                            .foregroundStyle(MobileTheme.accent)
                            .background(MobileTheme.surface, in: RoundedRectangle(cornerRadius: 15))
                            .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(MobileTheme.border) }
                    } else {
                        MobileAvatar(name: liveAccounts.first?.email ?? "Open Inbox", size: 44)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Account settings")
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search mail", text: $searchText)
                .focused($searchFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { searchFocused = false }
                .accessibilityIdentifier("mobile.search")
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .font(.subheadline)
        .padding(.leading, 13)
        .padding(.trailing, 5)
        .frame(minHeight: 44)
        .background(MobileTheme.surface, in: RoundedRectangle(cornerRadius: 13))
        .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(MobileTheme.border) }
    }

    private var categories: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 7) {
                categoryChip(nil)
                ForEach(MailCategory.allCases) { categoryChip($0) }
            }
            .padding(.trailing, 14)
        }
        .scrollIndicators(.hidden)
        .overlay(alignment: .trailing) {
            LinearGradient(colors: [.clear, MobileTheme.background], startPoint: .leading, endPoint: .trailing)
                .frame(width: 14)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .accessibilityLabel("Inbox categories")
    }

    private func categoryChip(_ filter: MailCategory?) -> some View {
        let selected = category == filter
        let tint = filter.map(MobileTheme.category) ?? MobileTheme.accent
        return Button {
            category = filter
            searchFocused = false
        } label: {
            Label(filter?.title ?? "All", systemImage: filter?.icon ?? "line.3.horizontal")
                .font(.subheadline.weight(selected ? .semibold : .medium))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .foregroundStyle(selected ? tint : .secondary)
                .background(selected ? tint.opacity(0.13) : MobileTheme.surface, in: Capsule())
                .overlay { Capsule().strokeBorder(selected ? tint.opacity(0.35) : MobileTheme.border) }
                .frame(minHeight: 42)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            inboxList
                .task(id: composeJump) {
                    guard composeJump > 0, let draft = compose else { return }
                    await Task.yield()
                    guard !Task.isCancelled, compose?.id == draft.id else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        proxy.scrollTo(draft.id, anchor: .top)
                    }
                }
        }
    }

    private var inboxList: some View {
        let conversations = rows
        return List {
            if let draft = compose {
                MobileComposeView(
                    draft: draft,
                    mailbox: mailbox,
                    authentication: authentication,
                    onClose: {
                        if compose?.id == draft.id { compose = nil }
                    },
                    onComplete: { _ in reload += 1 }
                )
                .modifier(MobileListRowStyle())
                .id(draft.id)
            }

            if !mailbox.errors.isEmpty, !isSample, mailbox.isShowing(liveRequest) {
                VStack(alignment: .leading, spacing: 8) {
                    Label(mailbox.errors.joined(separator: "\n"), systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Try again") { reload += 1 }
                        .font(.subheadline.weight(.semibold))
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MobileTheme.surface, in: RoundedRectangle(cornerRadius: 16))
                .modifier(MobileListRowStyle())
            }

            ForEach(conversations) { item in
                conversationRow(item)
            }

            if conversations.isEmpty {
                if loading {
                    ProgressView("Loading mail")
                        .frame(maxWidth: .infinity, minHeight: 156)
                        .modifier(MobileListRowStyle())
                } else if isSample || mailbox.errors.isEmpty {
                    ContentUnavailableView {
                        Label(query.isEmpty ? "No mail here" : "No matches",
                              systemImage: query.isEmpty ? "tray" : "magnifyingglass")
                    } description: {
                        Text(query.isEmpty ? "Messages in this mailbox will appear here." : "Try a different sender, subject, or search term.")
                    }
                    .modifier(MobileListRowStyle())
                }
            }

            if !isSample, mailbox.isShowing(liveRequest), !mailbox.nextPageTokens.isEmpty {
                Button {
                    guard let request = liveRequest else { return }
                    Task { await mailbox.loadMore(request, with: authentication) }
                } label: {
                    Group {
                        if mailbox.loading {
                            ProgressView()
                        } else {
                            Label("Load more", systemImage: "arrow.down")
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(MobileTheme.accent)
                .disabled(mailbox.loading)
                .modifier(MobileListRowStyle())
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("mobile.inbox.list")
        .refreshable {
            if let request = liveRequest { await mailbox.reload(request, with: authentication) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !searchFocused { inboxFooter }
        }
    }

    private var inboxFooter: some View {
        HStack {
            if !isSample {
                Button {
                    reload += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(MobileTheme.accent)
                .accessibilityLabel("Refresh mail")
            }
            Spacer()
            Button {
                searchFocused = false
                if compose == nil {
                    compose = MobileInlineDraft(request: .newMessage(account: liveAccounts.first, sample: isSample))
                }
                composeJump += 1
            } label: {
                Label(compose == nil ? "Compose" : "Continue Draft", systemImage: "square.and.pencil")
                    .foregroundStyle(.white)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .frame(minHeight: 46)
                    .background(Color(red: 0.22, green: 0.36, blue: 0.80), in: Capsule())
                    .shadow(color: Color(red: 0.15, green: 0.28, blue: 0.64).opacity(0.22), radius: 8, y: 3)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("mobile.compose")
        }
        .padding(.horizontal, 19)
        .padding(.vertical, 7)
        .background {
            LinearGradient(colors: [MobileTheme.background.opacity(0.88), MobileTheme.background],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
        }
    }

    private func conversationRow(_ item: MobileConversation) -> some View {
        Button {
            searchFocused = false
            path.append(item)
            if case .sample = item, item.isUnread { apply(.toggleRead, to: item) }
        } label: {
            MobileInboxRow(
                item: item,
                labels: labels(for: item).filter { $0.visibleInRows && item.labelIDs.contains($0.id) },
                showsAccount: isUnified
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("mobile.thread.\(item.id)")
        .swipeActions(edge: .leading) {
            Button {
                apply(.toggleRead, to: item)
            } label: {
                Label(item.isUnread ? "Mark as Read" : "Mark as Unread",
                      systemImage: item.isUnread ? "envelope.open" : "envelope.badge")
            }
            .tint(MobileTheme.accent)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: item.isInInbox && !item.isTrashed) {
            if item.isTrashed {
                Button { apply(.restore, to: item) } label: { Label("Restore", systemImage: "arrow.uturn.backward") }
                    .tint(MobileTheme.accent)
            } else {
                if item.isInInbox {
                    Button { apply(.archive, to: item) } label: { Label("Archive", systemImage: "archivebox") }
                        .tint(MobileTheme.accent)
                }
                Button(role: .destructive) { apply(.trash, to: item) } label: { Label("Trash", systemImage: "trash") }
            }
        }
        .contextMenu {
            Button {
                apply(.toggleStar, to: item)
            } label: {
                Label(item.isStarred ? "Remove Star" : "Star", systemImage: item.isStarred ? "star.slash" : "star")
            }
            Button { apply(.labels, to: item) } label: { Label("Labels", systemImage: "tag") }
            if !item.isInInbox && !item.isTrashed {
                Button { apply(.moveToInbox, to: item) } label: { Label("Move to Inbox", systemImage: "tray.and.arrow.down") }
            }
        }
        .modifier(MobileListRowStyle())
    }

    private var mailboxes: some View {
        NavigationStack {
            List {
                if !authentication.accounts.isEmpty {
                    Section("Accounts") {
                        if authentication.accounts.count > 1 {
                            accountMailbox("Unified Inbox", icon: "tray.2", selected: isUnified) {
                                selectAccount(nil)
                            }
                        }
                        ForEach(authentication.accounts) { account in
                            accountMailbox(
                                account.email, icon: "envelope",
                                selected: !isSample && liveAccounts.count == 1 && liveAccounts.first?.id == account.id
                            ) {
                                selectAccount(account.id)
                            }
                        }
                        accountMailbox("Sample Mailbox", icon: "tray", selected: isSample) {
                            preferSample = true
                            select(.inbox)
                        }
                    }
                }
                Section("Mailboxes") {
                    ForEach(MailSection.allCases) { folder in
                        Button {
                            select(folder)
                        } label: {
                            HStack {
                                Label(folder.title, systemImage: folder.icon)
                                Spacer()
                                if section == folder && selectedLabelID == nil {
                                    Image(systemName: "checkmark").foregroundStyle(MobileTheme.accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                if isUnified {
                    ForEach(liveAccounts) { account in
                        folderLabels(gmailLabels(for: account), title: account.email, accountID: account.id)
                    }
                } else {
                    folderLabels(labels, title: "Labels", accountID: liveAccounts.first?.id)
                }
            }
            .scrollContentBackground(.hidden)
            .background(MobileTheme.background.ignoresSafeArea())
            .navigationTitle("Mailboxes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { preferences = nil }
                }
            }
        }
    }

    private func accountMailbox(_ name: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Label(name, systemImage: icon)
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(MobileTheme.accent) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func folderLabels(_ entries: [MobileLabel], title: String, accountID: String?) -> some View {
        let visible = entries.filter(\.visibleInFolders)
        if !visible.isEmpty {
            Section(title) {
                ForEach(visible) { label in
                    Button {
                        if let accountID { selectedAccountID = accountID }
                        select(.inbox, labelID: label.id)
                    } label: {
                        HStack {
                            Label(label.name, systemImage: "tag")
                                .foregroundStyle(label.color)
                            Spacer()
                            if selectedLabelID == label.id && selectedAccount?.id == accountID {
                                Image(systemName: "checkmark").foregroundStyle(MobileTheme.accent)
                            } else if let count = label.unreadCount, count > 0 {
                                Text(count, format: .number).foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var accountSettings: some View {
        MobileAccountView(
            authentication: authentication,
            showingSample: isSample,
            useGmail: {
                selectAccount(nil)
            },
            useSample: {
                preferSample = true
                select(.inbox)
            },
            didDisconnect: { id in
                mailbox.forgetAccount(id)
                if selectedAccountID == id { selectedAccountID = "" }
                select(.inbox)
            }
        )
    }

    private func selectAccount(_ accountID: String?) {
        preferSample = false
        selectedAccountID = accountID ?? ""
        select(.inbox)
    }

    private func select(_ folder: MailSection, labelID: String? = nil) {
        section = folder
        selectedLabelID = labelID
        category = nil
        searchText = ""
        path = []
        preferences = nil
    }

    private func updated(_ item: MobileConversation) -> MobileConversation {
        switch item {
        case .sample(let thread):
            sample.threads.first { $0.id == thread.id }.map(MobileConversation.sample) ?? item
        case .gmail(let conversation):
            mailbox.conversations.first { $0.id == conversation.id }.map(MobileConversation.gmail) ?? item
        }
    }

    private func apply(_ action: MobileMailAction, to original: MobileConversation) {
        let item = updated(original)
        if action == .labels {
            labeling = item
            return
        }

        switch item {
        case .sample(let thread):
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                switch action {
                case .archive: sample.archive(thread.id)
                case .trash: sample.setTrashed(true, on: thread.id)
                case .restore: sample.setTrashed(false, on: thread.id)
                case .toggleRead: sample.setUnread(!thread.isUnread, on: thread.id)
                case .toggleStar: sample.toggleStar(thread.id)
                case .moveToInbox: sample.moveToInbox(thread.id)
                case .labels: break
                }
            }
        case .gmail(let row):
            let write: GmailMailbox.BulkAction
            switch action {
            case .archive: write = .archive
            case .trash: write = .trash
            case .restore: write = .restore
            case .toggleRead: write = row.isUnread ? .markRead : .markUnread
            case .toggleStar: write = .star(!row.isStarred)
            case .moveToInbox: write = .moveToInbox
            case .labels: return
            }
            Task {
                let result = await mailbox.performBulk(write, on: [row], with: authentication)
                if let failure = result.failed.first { error = failure.message }
            }
        }
    }

    private func setLabels(on item: MobileConversation, add: [String], remove: [String]) async throws {
        switch item {
        case .sample(let thread):
            sample.setLabels(on: thread.id, add: add, remove: remove)
        case .gmail(let row):
            try await mailbox.changeLabels(on: row, add: add, remove: remove, with: authentication)
        }
    }
}

private struct MobileListRowStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .listRowInsets(EdgeInsets(top: 3, leading: 19, bottom: 3, trailing: 19))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

private struct MobileInboxRow: View {
    let item: MobileConversation
    let labels: [MobileLabel]
    let showsAccount: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            if !typeSize.isAccessibilitySize {
                MobileAvatar(name: item.sender)
                    .padding(.top, 1)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if item.isUnread {
                        Circle()
                            .fill(MobileTheme.unread)
                            .frame(width: 6, height: 6)
                            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 3 }
                            .accessibilityHidden(true)
                    }
                    Text(item.sender)
                        .font(.subheadline.weight(item.isUnread ? .bold : .semibold))
                        .foregroundStyle(item.isUnread ? Color.primary : Color.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if item.hasKnownAttachment {
                        Image(systemName: "paperclip").accessibilityLabel("Attachment")
                    }
                    if item.isStarred {
                        Image(systemName: "star.fill")
                            .foregroundStyle(MobileTheme.category(.updates))
                            .accessibilityLabel("Starred")
                    }
                    if let date = item.date {
                        Text(date, format: .dateTime.month(.abbreviated).day())
                            .fixedSize()
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Text(item.subject)
                    .font(.subheadline.weight(item.isUnread ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                if !item.snippet.isEmpty {
                    Text(item.snippet)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                if showsAccount || !labels.isEmpty || item.messageCount > 1 {
                    HStack(spacing: 6) {
                        if showsAccount, case let .gmail(row) = item {
                            let tint = MobileTheme.tint(row.account.id)
                            Text(row.account.email.split(separator: "@").first.map(String.init) ?? row.account.email)
                                .lineLimit(1)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(tint)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(tint.opacity(0.13), in: Capsule())
                                .accessibilityLabel(row.account.email)
                        }
                        ForEach(labels.prefix(typeSize.isAccessibilitySize ? 1 : 2)) { label in
                            Text(label.name)
                                .lineLimit(1)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(label.color)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(label.color.opacity(0.13), in: Capsule())
                        }
                        Spacer(minLength: 4)
                        if item.messageCount > 1 {
                            HStack(spacing: 4) {
                                Image(systemName: "bubble.left.and.bubble.right")
                                Text(item.messageCount, format: .number)
                            }
                            .fixedSize()
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(item.messageCount) messages")
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background {
            RoundedRectangle(cornerRadius: 17)
                .fill(MobileTheme.surface)
                .overlay {
                    RoundedRectangle(cornerRadius: 17)
                        .fill(item.isUnread ? MobileTheme.accent.opacity(0.045) : .clear)
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 17)
                .strokeBorder(item.isUnread ? MobileTheme.accent.opacity(0.19) : MobileTheme.border.opacity(0.8))
        }
        .contentShape(RoundedRectangle(cornerRadius: 17))
        .accessibilityElement(children: .combine)
        .accessibilityValue(item.isUnread ? "Unread" : "")
    }
}

private struct MobileLabelPicker: View {
    let item: MobileConversation
    let labels: [MobileLabel]
    let save: ([String], [String]) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String>
    @State private var saving = false
    @State private var error: String?

    init(item: MobileConversation, labels: [MobileLabel], save: @escaping ([String], [String]) async throws -> Void) {
        self.item = item
        self.labels = labels
        self.save = save
        _selected = State(initialValue: item.labelIDs.intersection(labels.map(\.id)))
    }

    var body: some View {
        NavigationStack {
            List {
                if labels.isEmpty {
                    ContentUnavailableView("No labels", systemImage: "tag")
                }
                ForEach(labels) { label in
                    Toggle(isOn: Binding(
                        get: { selected.contains(label.id) },
                        set: { if $0 { selected.insert(label.id) } else { selected.remove(label.id) } }
                    )) {
                        Label(label.name, systemImage: "tag").foregroundStyle(label.color)
                    }
                }
                if let error { Text(error).foregroundStyle(.secondary) }
            }
            .scrollContentBackground(.hidden)
            .background(MobileTheme.background.ignoresSafeArea())
            .navigationTitle("Labels")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        Task {
                            saving = true
                            defer { saving = false }
                            let old = item.labelIDs.intersection(labels.map(\.id))
                            do {
                                try await save(selected.subtracting(old).sorted(), old.subtracting(selected).sorted())
                                dismiss()
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    }
                    .disabled(saving)
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }
}
