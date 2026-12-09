import SwiftUI
import UIKit

enum MobileTheme {
    static let background = adaptive(light: 0xF3F5FA, dark: 0x111622)
    static let surface = adaptive(light: 0xFFFFFF, dark: 0x1A2233)
    static let inset = adaptive(light: 0xEBEFF8, dark: 0x232D41)
    static let accent = adaptive(light: 0x3458CD, dark: 0xA7BAFF)
    static let border = adaptive(light: 0xDDE3EF, dark: 0x2F3B52)
    static let unread = adaptive(light: 0x365DDA, dark: 0x9BB4FF)

    static func tint(_ seed: String) -> Color {
        let index = seed.lowercased().utf8.reduce(0) { ($0 + Int($1)) % accents.count }
        return accents[index]
    }

    static func labelColor(_ value: String?, name: String) -> Color {
        switch value {
        case "purple": return category(.forums)
        case "cyan": return category(.social)
        case "orange": return category(.updates)
        case "blue": return category(.primary)
        default: break
        }
        guard let value, value.count == 7, value.first == "#",
              let hex = UInt32(value.dropFirst(), radix: 16) else { return tint(name) }
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        guard UIColor(mobileHex: hex).getHue(&hue, saturation: &saturation, brightness: nil, alpha: nil),
              saturation > 0.05 else { return tint(name) }
        let colorHue = hue
        let colorSaturation = max(saturation, 0.50)
        return Color(uiColor: UIColor { traits in
            if traits.userInterfaceStyle == .dark {
                return UIColor(hue: colorHue, saturation: colorSaturation * 0.52, brightness: 0.98, alpha: 1)
            }
            return UIColor(hue: colorHue, saturation: colorSaturation, brightness: 0.48, alpha: 1)
        })
    }

    static func category(_ category: MailCategory) -> Color {
        let index: Int
        switch category {
        case .primary: index = 0
        case .social: index = 1
        case .promotions: index = 2
        case .updates: index = 3
        case .forums: index = 4
        }
        return accents[index]
    }

    private static let accents: [Color] = [
        accent,
        adaptive(light: 0x08747E, dark: 0x77D6DC),
        adaptive(light: 0x287141, dark: 0x83DCAA),
        adaptive(light: 0x926018, dark: 0xF3C47B),
        adaptive(light: 0x7547A3, dark: 0xC8A9F6),
        adaptive(light: 0x9D4664, dark: 0xF5A7C2),
    ]

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { UIColor(mobileHex: $0.userInterfaceStyle == .dark ? dark : light) })
    }
}

private extension UIColor {
    convenience init(mobileHex: UInt32) {
        self.init(
            red: CGFloat(mobileHex >> 16) / 255,
            green: CGFloat((mobileHex >> 8) & 255) / 255,
            blue: CGFloat(mobileHex & 255) / 255,
            alpha: 1
        )
    }
}

struct MobileAvatar: View {
    let name: String
    var size: CGFloat = 42

    var body: some View {
        let tint = MobileTheme.tint(name)
        Text(initials)
            .font(.system(size: size * 0.31, weight: .semibold, design: .rounded))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.35))
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.35).strokeBorder(tint.opacity(0.2))
            }
            .accessibilityHidden(true)
    }

    private var initials: String {
        let localPart = name.split(separator: "@", maxSplits: 1).first.map(String.init) ?? name
        let parts = localPart.split { $0.isWhitespace || $0 == "." || $0 == "_" || $0 == "-" }
        if parts.count > 1, let first = parts.first?.first, let last = parts.last?.first {
            return String([first, last]).uppercased()
        }
        return localPart.isEmpty ? "?" : String(localPart.prefix(2)).uppercased()
    }
}

enum MobileConversation: Identifiable, Hashable {
    case sample(MailThread)
    case gmail(GmailConversation)

    var id: String {
        switch self {
        case .sample(let thread): "sample:\(thread.id)"
        case .gmail(let row): "gmail:\(row.account.id):\(row.reference.id)"
        }
    }

    var subject: String {
        switch self {
        case .sample(let thread): thread.subject
        case .gmail(let row): row.subject
        }
    }

    var sender: String {
        switch self {
        case .sample(let thread): thread.sender
        case .gmail(let row): row.sender
        }
    }

    var snippet: String {
        switch self {
        case .sample(let thread): thread.snippet
        case .gmail(let row): row.snippet
        }
    }

    var date: Date? {
        switch self {
        case .sample(let thread): thread.date
        case .gmail(let row): row.date
        }
    }

    var isUnread: Bool {
        switch self {
        case .sample(let thread): thread.isUnread
        case .gmail(let row): row.isUnread
        }
    }

    var isStarred: Bool {
        switch self {
        case .sample(let thread): thread.isStarred
        case .gmail(let row): row.isStarred
        }
    }

    var isTrashed: Bool {
        switch self {
        case .sample(let thread): thread.isTrashed
        case .gmail(let row): row.labelIDs.contains("TRASH")
        }
    }

    var isInInbox: Bool {
        switch self {
        case .sample(let thread): thread.isInInbox
        case .gmail(let row): row.labelIDs.contains("INBOX")
        }
    }

    var labelIDs: Set<String> {
        switch self {
        case .sample(let thread): thread.labelIDs
        case .gmail(let row): row.labelIDs
        }
    }

    var messageCount: Int {
        switch self {
        case .sample(let thread): thread.messages.count
        case .gmail(let row): row.count ?? 0
        }
    }

    var category: MailCategory? {
        switch self {
        case .sample(let thread): thread.category
        case .gmail(let row): MailCategory.allCases.first { row.labelIDs.contains($0.mobileGmailID) }
        }
    }

    var hasKnownAttachment: Bool {
        switch self {
        case .sample(let thread): thread.hasAttachment
        case .gmail(let row): row.metadata?.messages.contains { !$0.attachments.isEmpty } ?? false
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension MailCategory {
    var mobileGmailID: String {
        self == .primary ? "CATEGORY_PERSONAL" : "CATEGORY_\(rawValue.uppercased())"
    }
}

enum MobileMailAction: Equatable {
    case archive, trash, restore, toggleRead, toggleStar, moveToInbox, labels
}

struct MobileLabel: Identifiable {
    let id: String
    let name: String
    let color: Color
    let unreadCount: Int?
    var visibleInRows = true
    var visibleInFolders = true
}
