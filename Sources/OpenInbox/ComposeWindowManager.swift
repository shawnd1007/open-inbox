import AppKit
import SwiftUI

@MainActor
final class ComposeWindowManager: ObservableObject {
    private var windows: [UUID: ComposeWindowController] = [:]

    func open(
        request: ComposeRequest, authentication: GoogleOAuth, accountColors: AccountColors,
        recipientDirectory: RecipientDirectory,
        onSave: @escaping () -> Void
    ) {
        if let existing = windows[request.id] {
            existing.present()
            return
        }
        if let draftID = request.draftID,
           let existing = windows.values.first(where: {
               $0.session.draftID == draftID && $0.session.fields.senderID == request.account?.id
           }) {
            existing.present()
            return
        }

        let id = request.id
        let session = ComposeSession(
            authentication: authentication, request: request, recipientDirectory: recipientDirectory, onSave: onSave
        )
        let controller = ComposeWindowController(session: session, accountColors: accountColors) { [weak self] in
            self?.windows.removeValue(forKey: id)
        }
        if let previous = NSApp.keyWindow, windows.values.contains(where: { $0.window === previous }) {
            _ = controller.window?.cascadeTopLeft(from: NSPoint(x: previous.frame.minX, y: previous.frame.maxY))
        }
        windows[id] = controller
        controller.present()
    }
}

@MainActor
private final class ComposeWindowController: NSWindowController, NSWindowDelegate {
    let session: ComposeSession
    private var onClose: (() -> Void)?
    private var confirmingDiscard = false

    init(session: ComposeSession, accountColors: AccountColors, onClose: @escaping () -> Void) {
        self.session = session
        self.onClose = onClose

        let size = NSSize(width: 680, height: 530)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)

        window.title = session.title
        window.identifier = NSUserInterfaceItemIdentifier("open-inbox.compose")
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: ComposeSheet(session: session, accountColors: accountColors))
        window.contentMinSize = NSSize(width: 550, height: 430)
        window.setContentSize(size)
        window.center()
        session.didSend = { [weak self] in self?.window?.close() }
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func present() {
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard session.operation == nil, !confirmingDiscard else { return false }
        guard session.isDirty else { return true }

        confirmingDiscard = true
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Discard unsaved changes?"
        if session.draftID == nil {
            alert.informativeText = "Save a draft if you want to keep this message for later."
        } else {
            alert.informativeText = "The last version saved in Gmail will still be available."
        }
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Discard Changes")
        alert.beginSheetModal(for: sender) { [weak self, weak sender] response in
            guard let self else { return }
            self.confirmingDiscard = false
            if response == .alertSecondButtonReturn { sender?.close() }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        let release = onClose
        onClose = nil
        session.didSend = nil
        Task { release?() }
    }
}
