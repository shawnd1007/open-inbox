import CryptoKit
import SwiftUI

enum AccountSwatch: String, CaseIterable, Identifiable {
    case blue, orange, green, purple, rose, teal, amber, slate

    var id: String { rawValue }
    var name: String { rawValue.capitalized }

    var color: Color {
        InboxTheme.color("OpenInboxAccount-\(rawValue)", light: tones.light, dark: tones.dark)
    }

    private var tones: (light: UInt32, dark: UInt32) {
        switch self {
        case .blue: (0x1767B1, 0x78BAFF)
        case .orange: (0xA54414, 0xFDB57F)
        case .green: (0x1C784B, 0x70DA9C)
        case .purple: (0x7044A6, 0xC4A5FF)
        case .rose: (0xB52F59, 0xFF9BB9)
        case .teal: (0x087181, 0x6DDBE1)
        case .amber: (0x805B00, 0xF9D67D)
        case .slate: (0x526077, 0xA8B6D1)
        }
    }
}

@MainActor
final class AccountColors: ObservableObject {
    private static let preference = "accounts.colorChoices"
    private let defaults: UserDefaults
    @Published private var choices: [String: String]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        choices = defaults.dictionary(forKey: Self.preference) as? [String: String] ?? [:]
    }

    func selectedSwatch(for accountID: String) -> AccountSwatch? {
        choices[Self.preferenceID(accountID)].flatMap(AccountSwatch.init(rawValue:))
    }

    func set(_ swatch: AccountSwatch?, for accountID: String) {
        let key = Self.preferenceID(accountID)
        guard choices[key] != swatch?.rawValue else { return }
        choices[key] = swatch?.rawValue
        defaults.set(choices, forKey: Self.preference)
    }

    func swatch(for accountID: String, among accounts: [GoogleAccount]) -> AccountSwatch {
        if let choice = selectedSwatch(for: accountID) { return choice }
        let palette = AccountSwatch.allCases
        let automaticStart = Self.startingIndex(for: accountID)
        var reserved = Set(accounts.compactMap { selectedSwatch(for: $0.id) })
        for id in Set(accounts.map(\.id)).sorted() where selectedSwatch(for: id) == nil {
            let start = Self.startingIndex(for: id)
            let available = (0..<palette.count)
                .map { palette[(start + $0) % palette.count] }
                .first { !reserved.contains($0) }
            let swatch = available ?? palette[start]
            if id == accountID { return swatch }
            reserved.insert(swatch)
        }
        return palette[automaticStart]
    }

    private static func preferenceID(_ accountID: String) -> String {
        Data(SHA256.hash(data: Data(accountID.utf8))).base64EncodedString()
    }

    private static func startingIndex(for accountID: String) -> Int {
        let first = Data(SHA256.hash(data: Data(accountID.utf8))).first ?? 0
        return Int(first) % AccountSwatch.allCases.count
    }
}
