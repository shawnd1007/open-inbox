import AppKit
import Carbon.HIToolbox
import SwiftUI
import WebKit

enum MailboxShortcut: Equatable {
    case selectAll, deselect, previous, next, extendPrevious, extendNext
    case archive, trash, markRead, markUnread, move, labels, star
    case reply, replyAll, forward, search, refresh, newLabel, help

    fileprivate var allowsRepeat: Bool {
        switch self {
        case .previous, .next, .extendPrevious, .extendNext: true
        default: false
        }
    }
}

struct MailboxKeyboardMonitor: NSViewRepresentable {
    let perform: (MailboxShortcut) -> Bool

    func makeNSView(context: Context) -> MailboxKeyboardEventView { MailboxKeyboardEventView() }

    func updateNSView(_ view: MailboxKeyboardEventView, context: Context) {
        view.perform = perform
    }

    static func dismantleNSView(_ view: MailboxKeyboardEventView, coordinator: ()) {
        view.stopMonitoring()
        view.perform = nil
    }
}

@MainActor
final class MailboxKeyboardEventView: NSView {
    var perform: ((MailboxShortcut) -> Bool)?
    private var monitor: Any?
    private var lastHandledKey: UInt16?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopMonitoring()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        lastHandledKey = nil
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, window.isKeyWindow, event.windowNumber == window.windowNumber,
              window.attachedSheet == nil, window.sheetParent == nil, NSApp.modalWindow == nil,
              !Self.protectsKeyboardInput(window.firstResponder) else { return event }

        if !event.isARepeat { lastHandledKey = nil }
        guard let command = ShortcutSection.command(for: event) else { return event }
        if event.isARepeat, !command.allowsRepeat {
            return lastHandledKey == event.keyCode ? nil : event
        }

        guard perform?(command) == true else { return event }
        lastHandledKey = event.keyCode
        return nil
    }

    private static func protectsKeyboardInput(_ responder: NSResponder?) -> Bool {
        if responder is NSTextInputClient || responder is NSText { return true }
        var view = responder as? NSView
        while let current = view {
            if current is NSTextField || current is WKWebView { return true }
            view = current.superview
        }
        return false
    }
}

struct KeyboardShortcutsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Keyboard Shortcuts")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 19) {
                    ForEach(ShortcutSection.sections) { section in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(section.title)
                                .font(.headline)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(section.bindings) { binding in
                                HStack(spacing: 12) {
                                    Text(binding.title)
                                    Spacer(minLength: 4)
                                    Text(binding.keys.map(\.display).joined(separator: "  or  "))
                                        .font(.system(.callout, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .fixedSize()
                                        .accessibilityLabel(binding.keys.map(\.spoken).joined(separator: " or "))
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
        }
        .frame(minWidth: 475, idealWidth: 530, minHeight: 475, idealHeight: 540)
    }
}

private struct ShortcutSection: Identifiable {
    let title: String
    let bindings: [ShortcutBinding]
    var id: String { title }

    static let sections: [Self] = [
        .init(title: "Selection and navigation", bindings: [
            .init("Select all loaded conversations", .selectAll, .init("a", .command)),
            .init("Clear selection", .deselect, .init(.escape)),
            .init("Previous conversation", .previous, .init(.up), .init("[", .control)),
            .init("Next conversation", .next, .init(.down), .init("]", .control)),
            .init("Extend selection upward", .extendPrevious, .init(.up, .shift)),
            .init("Extend selection downward", .extendNext, .init(.down, .shift))
        ]),
        .init(title: "Mailbox actions", bindings: [
            .init("Archive", .archive, .init("e", .control)),
            .init("Move to Trash", .trash, .init(.delete), .init(.delete, .command)),
            .init("Mark as Read", .markRead, .init("t", .command)),
            .init("Mark as Unread", .markUnread, .init("t", [.shift, .command])),
            .init("Move conversation", .move, .init("m", [.shift, .command])),
            .init("Manage labels", .labels, .init("l", .command)),
            .init("Star or unstar", .star, .init("5", .control)),
            .init("New label", .newLabel, .init("n", [.shift, .command]))
        ]),
        .init(title: "Compose", bindings: [
            .init("New message", nil, .init("n", .command)),
            .init("Reply", .reply, .init("r", .command)),
            .init("Reply All", .replyAll, .init("r", [.shift, .command])),
            .init("Forward", .forward, .init("j", .command)),
            .init("Save Draft", nil, .init("s", .command)),
            .init("Send Message", nil, .init(.returnKey, .command))
        ]),
        .init(title: "Search and help", bindings: [
            .init("Search Gmail", .search, .init("f", .command), .init("f", [.option, .command]), .init("f", [.shift, .command])),
            .init("Refresh mailbox", .refresh, .init("k", [.control, .command]), .init("r", [.option, .command])),
            .init("Show this list", .help, .init("/", .command))
        ])
    ]

    private static let routedBindings = sections.flatMap(\.bindings).filter { $0.command != nil }

    static func command(for event: NSEvent) -> MailboxShortcut? {
        routedBindings.first { binding in binding.keys.contains { $0.matches(event) } }?.command
    }
}

private struct ShortcutBinding: Identifiable {
    let title: String
    let command: MailboxShortcut?
    let keys: [ShortcutKey]
    var id: String { title }

    init(_ title: String, _ command: MailboxShortcut?, _ keys: ShortcutKey...) {
        self.title = title
        self.command = command
        self.keys = keys
    }
}

private struct ShortcutKey {
    enum Key {
        case character(String), up, down, delete, escape, returnKey

        var display: String {
            switch self {
            case .character(let value): value.uppercased()
            case .up: "↑"
            case .down: "↓"
            case .delete: "⌫"
            case .escape: "Esc"
            case .returnKey: "↩"
            }
        }

        var spoken: String {
            switch self {
            case .up: "Up Arrow"
            case .down: "Down Arrow"
            case .delete: "Delete"
            case .escape: "Escape"
            case .returnKey: "Return"
            case .character("["): "Left Bracket"
            case .character("]"): "Right Bracket"
            case .character("/"): "Slash"
            case .character(let value): value.uppercased()
            }
        }

        func matches(_ event: NSEvent) -> Bool {
            let code = Int(event.keyCode)
            switch self {
            case .up: return code == kVK_UpArrow
            case .down: return code == kVK_DownArrow
            case .delete: return code == kVK_Delete || code == kVK_ForwardDelete
            case .escape: return code == kVK_Escape
            case .returnKey: return code == kVK_Return || code == kVK_ANSI_KeypadEnter
            case .character(let value):
                if event.charactersIgnoringModifiers?.lowercased() == value { return true }
                // Some keyboard layouts deliver a control character instead of a bracket.
                if value == "[" { return code == kVK_ANSI_LeftBracket && event.characters == "\u{1B}" }
                if value == "]" { return code == kVK_ANSI_RightBracket && event.characters == "\u{1D}" }
                return false
            }
        }
    }

    let key: Key
    let modifiers: NSEvent.ModifierFlags

    private static let modifierNames: [(flag: NSEvent.ModifierFlags, display: String, spoken: String)] = [
        (.control, "⌃", "Control"),
        (.option, "⌥", "Option"),
        (.shift, "⇧", "Shift"),
        (.command, "⌘", "Command")
    ]

    init(_ key: Key, _ modifiers: NSEvent.ModifierFlags = []) {
        self.key = key
        self.modifiers = modifiers
    }

    init(_ key: String, _ modifiers: NSEvent.ModifierFlags = []) {
        self.init(.character(key), modifiers)
    }

    var display: String { Self.modifierNames.filter { modifiers.contains($0.flag) }.map(\.display).joined() + key.display }

    var spoken: String {
        (Self.modifierNames.filter { modifiers.contains($0.flag) }.map(\.spoken) + [key.spoken]).joined(separator: " plus ")
    }

    func matches(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.control, .option, .shift, .command]) == modifiers && key.matches(event)
    }
}
