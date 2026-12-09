import Foundation

enum MailSection: String, CaseIterable, Identifiable, Hashable {
    case inbox, starred, drafts, sent, archive, allMail, spam, trash

    var id: String { rawValue }

    var title: String {
        switch self {
        case .inbox: "Inbox"
        case .starred: "Starred"
        case .drafts: "Drafts"
        case .sent: "Sent"
        case .archive: "Archive"
        case .allMail: "All Mail"
        case .spam: "Spam"
        case .trash: "Trash"
        }
    }

    var icon: String {
        switch self {
        case .inbox: "tray"
        case .starred: "star"
        case .drafts: "doc"
        case .sent: "paperplane"
        case .archive: "archivebox"
        case .allMail: "tray.full"
        case .spam: "exclamationmark.octagon"
        case .trash: "trash"
        }
    }
}

enum MailCategory: String, CaseIterable, Identifiable, Hashable {
    case primary, social, promotions, updates, forums

    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    var icon: String {
        switch self {
        case .primary: "tray"
        case .social: "person.2"
        case .promotions: "tag"
        case .updates: "bell"
        case .forums: "bubble.left.and.bubble.right"
        }
    }
}

struct MailLabel: Identifiable, Hashable {
    let id: String
    let name: String
    let color: String
}

struct MailMessage: Identifiable, Hashable {
    let id: String
    let sender: String
    let address: String
    let date: Date
    let body: String
    let isOutgoing: Bool
}

struct MailThread: Identifiable, Hashable {
    let id: String
    let subject: String
    let category: MailCategory
    var labelIDs: Set<String>
    let messages: [MailMessage]
    let hasAttachment: Bool
    var isUnread: Bool
    var isStarred: Bool
    // Keep the original Inbox membership until the thread is restored from Trash.
    var isInInbox: Bool
    var isTrashed = false

    var sender: String {
        messages.last(where: { !$0.isOutgoing })?.sender ?? messages.last?.sender ?? ""
    }

    var date: Date { messages.last?.date ?? .distantPast }

    var snippet: String {
        messages.last?.body.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
    }
}

struct Mailbox {
    private(set) var labels: [MailLabel]
    private(set) var threads: [MailThread]

    func threads(in section: MailSection, category: MailCategory, labelID: String?, query: String) -> [MailThread] {
        let terms = Self.searchTokens(in: query)
        let showsTrash = (section == .trash && labelID == nil) || terms.contains { term in
            let token = term.lowercased()
            return token == "in:trash" || token == "label:trash"
        }
        return threads.filter { thread in
            guard thread.isTrashed == showsTrash else { return false }
            if let labelID {
                guard thread.labelIDs.contains(labelID) else { return false }
            } else if terms.isEmpty {
                guard belongs(thread, to: section) else { return false }
                if section == .inbox && thread.category != category { return false }
            }
            return terms.allSatisfy { matches($0, thread: thread) }
        }.sorted { $0.date > $1.date }
    }

    mutating func toggleStar(_ id: String) {
        guard let index = threads.firstIndex(where: { $0.id == id }) else { return }
        threads[index].isStarred.toggle()
    }

    mutating func setStarred(_ starred: Bool, on id: String) {
        guard let index = threads.firstIndex(where: { $0.id == id }) else { return }
        threads[index].isStarred = starred
    }

    mutating func markRead(_ id: String) {
        setUnread(false, on: id)
    }

    mutating func setUnread(_ unread: Bool, on id: String) {
        guard let index = threads.firstIndex(where: { $0.id == id }) else { return }
        threads[index].isUnread = unread
    }

    mutating func archive(_ id: String) {
        guard let index = threads.firstIndex(where: { $0.id == id }), !threads[index].isTrashed else { return }
        threads[index].isInInbox = false
    }

    mutating func moveToInbox(_ id: String) {
        guard let index = threads.firstIndex(where: { $0.id == id }), !threads[index].isTrashed else { return }
        threads[index].isInInbox = true
    }

    mutating func setTrashed(_ trashed: Bool, on id: String) {
        guard let index = threads.firstIndex(where: { $0.id == id }) else { return }
        threads[index].isTrashed = trashed
    }

    mutating func setLabels(on id: String, add: [String], remove: [String]) {
        guard let index = threads.firstIndex(where: { $0.id == id }) else { return }
        threads[index].labelIDs.formUnion(add)
        threads[index].labelIDs.subtract(remove)
    }

    mutating func createLabel(_ name: String) throws {
        guard !labels.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw GmailClientError.labelAlreadyExists
        }
        labels.append(MailLabel(id: UUID().uuidString, name: name, color: "blue"))
    }

    private func belongs(_ thread: MailThread, to section: MailSection) -> Bool {
        guard !thread.isTrashed || section == .trash else { return false }
        return switch section {
        case .inbox: thread.isInInbox
        case .starred: thread.isStarred
        case .drafts, .spam: false
        case .trash: thread.isTrashed
        case .sent: thread.messages.contains(where: \.isOutgoing)
        case .archive: !thread.isInInbox && thread.messages.contains(where: { !$0.isOutgoing })
        case .allMail: true
        }
    }

    private func matches(_ term: String, thread: MailThread) -> Bool {
        let fieldAndValue = term.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        if fieldAndValue.count == 2, !fieldAndValue[1].isEmpty {
            let value = String(fieldAndValue[1])
            switch (fieldAndValue[0].lowercased(), value.lowercased()) {
            case ("from", _):
                return thread.messages.contains {
                    $0.sender.localizedStandardContains(value) || $0.address.localizedStandardContains(value)
                }
            case ("subject", _):
                return thread.subject.localizedStandardContains(value)
            case ("in", "trash"):
                return thread.isTrashed
            case ("label", _):
                if value.lowercased() == "unread" { return thread.isUnread }
                if let section = MailSection.allCases.first(where: {
                    $0.title.caseInsensitiveCompare(value) == .orderedSame
                }) {
                    return belongs(thread, to: section)
                }
                return labels.contains { label in
                    thread.labelIDs.contains(label.id) &&
                        (label.name.caseInsensitiveCompare(value) == .orderedSame ||
                         label.id.caseInsensitiveCompare(value) == .orderedSame)
                }
            case ("is", "unread"):
                return thread.isUnread
            case ("is", "starred"):
                return thread.isStarred
            case ("has", "attachment"):
                return thread.hasAttachment
            default:
                break
            }
        }

        return thread.subject.localizedStandardContains(term) || thread.messages.contains {
            $0.sender.localizedStandardContains(term) || $0.address.localizedStandardContains(term) ||
                $0.body.localizedStandardContains(term)
        }
    }

    private static func searchTokens(in query: String) -> [String] {
        var tokens: [String] = []
        var token = ""
        var isQuoted = false

        for character in query {
            if character == "\"" {
                isQuoted.toggle()
            } else if character.isWhitespace && !isQuoted {
                if !token.isEmpty { tokens.append(token) }
                token = ""
            } else {
                token.append(character)
            }
        }

        if !token.isEmpty { tokens.append(token) }
        return tokens
    }
}

extension Mailbox {
    static let sampleAddress = "jordan@example.com"

    static let demo: Mailbox = {
        func message(
            _ id: String, _ sender: String, _ address: String,
            day: Int, hour: Int, minute: Int = 0, body: String, outgoing: Bool = false
        ) -> MailMessage {
            let components = DateComponents(
                calendar: Calendar(identifier: .gregorian), timeZone: TimeZone(secondsFromGMT: -5 * 3_600),
                year: 2026, month: 12, day: day, hour: hour, minute: minute
            )
            guard let date = components.date else { preconditionFailure("Invalid demo message date") }
            return MailMessage(id: id, sender: sender, address: address, date: date, body: body, isOutgoing: outgoing)
        }

        func thread(
            _ id: String, _ subject: String, category: MailCategory = .primary, labels: Set<String> = [],
            unread: Bool = false, starred: Bool = false, inbox: Bool = true, attachment: Bool = false,
            messages: [MailMessage]
        ) -> MailThread {
            MailThread(id: id, subject: subject, category: category, labelIDs: labels, messages: messages,
                       hasAttachment: attachment, isUnread: unread, isStarred: starred, isInInbox: inbox)
        }

        return Mailbox(labels: [
            MailLabel(id: "studio", name: "Studio", color: "purple"),
            MailLabel(id: "community", name: "Community", color: "cyan"),
            MailLabel(id: "travel", name: "Travel", color: "orange"),
            MailLabel(id: "reading-list", name: "Reading List", color: "blue"),
        ], threads: [
            thread("winter-market", "Winter market posters are ready", labels: ["studio", "community"],
                   unread: true, starred: true, attachment: true, messages: [
                message("winter-market-1", "Maya Chen", "maya@northbank.example.com", day: 7, hour: 16, minute: 24, body: """
                    Hi Jordan,

                    I’m pulling together the poster for Saturday’s winter market. Do you have the final hours and the address for the south entrance?

                    Thanks,
                    Maya
                    """),
                message("winter-market-2", "Jordan Lee", sampleAddress, day: 7, hour: 17, minute: 3, body: """
                    It’s 10 to 3. The south entrance is on Willow Street, beside the bike racks. I’ll bring painter’s tape on Friday.
                    """, outgoing: true),
                message("winter-market-3", "Maya Chen", "maya@northbank.example.com", day: 8, hour: 9, minute: 42, body: """
                    The final poster is attached. I made a full-size version for the noticeboards and a smaller one the vendors can share.

                    Can you give the event hours one last look before I send it to the printer? I’ll keep the proof open until noon.

                    Thanks,
                    Maya

                    On Dec 7, 2026, Jordan Lee wrote:
                    > It’s 10 to 3. The south entrance is on Willow Street, beside the bike racks.
                    """),
            ]),
            thread("greenway", "Saturday on the greenway?", labels: ["travel"], unread: true, messages: [
                message("greenway-1", "Theo Brooks", "theo.brooks@example.net", day: 8, hour: 8, minute: 16, body: """
                    Want to take the greenway out to the old mill Saturday morning? I’m thinking 9 at the footbridge, then coffee on the way back.

                    I can bring an extra light if you need one.
                    """),
            ]),
            thread("typography", "A type option for Field Notes", labels: ["studio"], unread: true, messages: [
                message("typography-1", "Imani Reed", "imani@northbank.example.com", day: 7, hour: 15, minute: 52, body: """
                    I tried a rounder typeface on the section headings. The narrower one reads better at caption size, so I’d keep it for the map keys.

                    Let’s look at both printed before we decide.
                    """),
            ]),
            thread("repair-cafe", "Repair café volunteer shifts", labels: ["community"], starred: true, messages: [
                message("repair-cafe-1", "Sam Rivera", "sam@bayview.example.org", day: 6, hour: 11, minute: 28, body: """
                    We have two openings for Saturday afternoon, one at the welcome desk and one in the sewing room. Let me know if either fits your schedule.
                    """),
                message("repair-cafe-2", "Jordan Lee", sampleAddress, day: 7, hour: 12, minute: 7, body: """
                    Put me down for the welcome desk. I can arrive by 12:30 to lay out the sign-in sheets.
                    """, outgoing: true),
            ]),
            thread("garden", "Seed swap table map", labels: ["community"], attachment: true, messages: [
                message("garden-1", "Nora Patel", "nora@bayview.example.org", day: 7, hour: 10, minute: 5, body: """
                    I’ve attached the room map for the swap. The seed sorting table will sit by the windows, and the kids’ potting station has moved closer to the sink.

                    Someone left a box of empty envelopes last year. Do you remember which closet we put it in?
                    """),
            ]),
            thread("map-book", "That book on hand-drawn maps", labels: ["reading-list"], messages: [
                message("map-book-1", "Elena Park", "elena.park@example.com", day: 6, hour: 18, minute: 39, body: """
                    The one I mentioned at dinner was The Map as Art. A used copy turned up at the shop by the station, so I put it on hold under your name through Friday.

                    No pressure if your reading pile is already full.
                    """),
            ]),
            thread("packing-list", "Cabin packing list", labels: ["travel"], messages: [
                message("packing-list-1", "Luca Bell", "luca.bell@example.net", day: 6, hour: 9, minute: 12, body: """
                    The cabin has blankets, pans, and a kettle. The host asked us to bring towels and a flashlight for the path down from the parking lot.

                    I’m bringing soup for the first night.
                    """),
            ]),
            thread("paint", "Paint samples for the workroom", labels: ["studio"], inbox: false, messages: [
                message("paint-1", "Maya Chen", "maya@northbank.example.com", day: 5, hour: 15, minute: 8, body: """
                    I taped the samples near the north window. The warm white looked yellow in the afternoon, so I’d go with the linen shade by the door.
                    """),
            ]),
            thread("potluck", "January potluck", labels: ["community"], inbox: false, messages: [
                message("potluck-1", "Jordan Lee", sampleAddress, day: 4, hour: 19, minute: 4, body: """
                    Would Sunday the 10th work for the next potluck? I can host and make chili. Feel free to bring a side or just come as you are.
                    """, outgoing: true),
            ]),
            thread("photo-walk", "Three photos from the river walk", category: .social, unread: true, attachment: true, messages: [
                message("photo-walk-1", "Avery Cole", "avery.cole@example.net", day: 8, hour: 8, minute: 54, body: """
                    Here are the three shots I liked from Sunday. The one with the streetlight reflected in the puddle ended up being my favorite.

                    I’m going back after the next rain if you want to join.
                    """),
            ]),
            thread("film-club", "Your film club pick made the shortlist", category: .social, messages: [
                message("film-club-1", "Harbor Film Club", "hello@harborfilms.example.org", day: 6, hour: 16, minute: 25, body: """
                    Your pick for January’s screening made it through the first round. We’ll vote at Thursday’s meeting, and the projector room opens at 6:30.
                    """),
            ]),
            thread("bookshop", "The bookshop’s winter shelf", category: .promotions, labels: ["reading-list"], unread: true, messages: [
                message("bookshop-1", "Stairwell Books", "hello@stairwellbooks.example.com", day: 8, hour: 7, minute: 10, body: """
                    We stocked the front table with short novels, nature essays, and pocket-size cookbooks. The shelf will stay up through the end of December.
                    """),
            ]),
            thread("bike-shop", "December bike tune-up appointments", category: .promotions, messages: [
                message("bike-shop-1", "Pedal Yard", "service@pedalyard.example.com", day: 5, hour: 12, minute: 28, body: """
                    We have weekday tune-up slots for the next two weeks. Drop off before 10 and we can usually have your bike ready by closing.
                    """),
            ]),
            thread("rail", "Train reservation confirmed", category: .updates, labels: ["travel"], unread: true, attachment: true, messages: [
                message("rail-1", "Canal Line Rail", "tickets@canalline.example.net", day: 7, hour: 18, minute: 33, body: """
                    Your Friday reservation is confirmed. The 4:20 p.m. train leaves from Central Station. Your ticket is attached, and the platform number will appear on the boards before departure.
                    """),
            ]),
            thread("library", "Library holds ready for pickup", category: .updates, labels: ["reading-list"], messages: [
                message("library-1", "Bayview Library", "holds@bayview.example.org", day: 6, hour: 10, minute: 47, body: """
                    Two items are waiting on the holds shelf at the East Branch. We’ll keep them there through December 14. The branch closes at 6 p.m. on weekdays.
                    """),
            ]),
        ])
    }()
}
