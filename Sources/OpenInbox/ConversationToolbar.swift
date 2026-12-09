import SwiftUI

enum ConversationCommand: Hashable {
    case archive, trash, read, move, labels, star
    case reply, replyAll, forward, editDraft
}

struct ConversationToolbarState: Equatable {
    let inInbox: Bool
    let unread: Bool
    let starred: Bool
    let inTrash: Bool
    let canTrash: Bool
    let canReply: Bool
    let canEditDraft: Bool
}

struct ConversationToolbar: View {
    let state: ConversationToolbarState?
    let busy: Bool
    let perform: (ConversationCommand) -> Void

    var body: some View {
        HStack(spacing: 9) {
            triage
            Rectangle()
                .fill(InboxTheme.divider)
                .frame(width: 1, height: 16)
                .accessibilityHidden(true)
            respond
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(InboxTheme.chromeBackground)
        .disabled(state == nil || busy)
    }

    private var triage: some View {
        group("Organize conversation") {
            control(
                .archive, state?.inInbox == false ? "Move to Inbox" : "Archive",
                icon: state?.inInbox == false ? "tray.and.arrow.down" : "archivebox",
                available: state?.inTrash != true
            )
            control(
                .trash, state?.inTrash == true ? "Restore from Trash" : "Move to Trash",
                icon: state?.inTrash == true ? "arrow.uturn.backward" : "trash",
                available: state?.canTrash == true
            )
            control(
                .read, state?.unread == true ? "Mark as Read" : "Mark as Unread",
                icon: state?.unread == true ? "envelope.open" : "envelope.badge"
            )
            control(
                .move, "Move Conversation", icon: "folder",
                shortcut: KeyboardShortcut("m", modifiers: [.command, .shift]),
                available: state?.inTrash != true
            )
            control(.labels, "Manage Labels", icon: "tag", shortcut: KeyboardShortcut("l", modifiers: .command))
            control(
                .star, state?.starred == true ? "Remove Star" : "Star Conversation",
                icon: state?.starred == true ? "star.fill" : "star",
                selected: state?.starred == true
            )
        }
    }

    private var respond: some View {
        group("Respond to conversation") {
            if state?.canEditDraft == true {
                control(.editDraft, "Edit Draft", icon: "pencil.line")
            } else {
                control(
                    .reply, "Reply", icon: "arrowshape.turn.up.left",
                    shortcut: KeyboardShortcut("r", modifiers: .command),
                    available: state?.canReply == true
                )
                control(
                    .replyAll, "Reply All", icon: "arrowshape.turn.up.left.2",
                    shortcut: KeyboardShortcut("r", modifiers: [.command, .shift]),
                    available: state?.canReply == true
                )
                control(
                    .forward, "Forward", icon: "arrowshape.turn.up.right",
                    available: state?.canReply == true
                )
            }
        }
    }

    private func group<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 1, content: content)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
    }

    private func control(
        _ command: ConversationCommand, _ title: String, icon: String,
        shortcut: KeyboardShortcut? = nil, available: Bool = true, selected: Bool = false
    ) -> some View {
        ToolbarControl(title: title, icon: icon, selected: selected) { perform(command) }
            .keyboardShortcut(shortcut)
            .disabled(!available)
    }

    private struct ToolbarControl: View {
        let title: String
        let icon: String
        let selected: Bool
        let action: () -> Void
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false

        var body: some View {
            Button(action: action) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected && isEnabled ? InboxTheme.starred : Color.secondary)
                    .opacity(isEnabled ? 1 : 0.36)
                    .frame(width: 28, height: 28)
                    .background {
                        if hovered && isEnabled {
                            RoundedRectangle(cornerRadius: 5)
                                .fill(InboxTheme.selection)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(title)
            .accessibilityLabel(title)
            .onHover { hovered = $0 }
        }
    }
}
