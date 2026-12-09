import SwiftUI

enum InboxTheme {
    static let accent = color("OpenInboxAccent", light: 0x085CB3, dark: 0x42BDFF)
    static let chromeBackground = color("OpenInboxChrome", light: 0xF7F9FC, dark: 0x22252B)
    static let sidebarBackground = color("OpenInboxSidebar", light: 0xEEF2F8, dark: 0x1D2026)
    static let readerBackground = color("OpenInboxReader", light: 0xFCFDFF, dark: 0x191C21)
    static let divider = color("OpenInboxDivider", light: 0xDCE2EA, dark: 0x353A43)
    static let selection = accent.opacity(0.15)
    static let starred = AccountSwatch.amber.color
    static let trash = color("OpenInboxTrash", light: 0xAA352F, dark: 0xFF9B93)

    static let icon = Bundle.main.url(forResource: "OpenInboxIcon", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }

    static func color(_ name: String, light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: NSColor.Name(name)) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}
