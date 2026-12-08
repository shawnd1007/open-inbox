import AppKit
import SwiftUI

struct ConversationSwipeAction {
    let title: String
    let systemImage: String
    let tint: Color
    let perform: () -> Void
}

struct ConversationSwipeReveal<ID: Hashable>: Equatable {
    let rowID: ID
    let edge: HorizontalEdge
}

struct ConversationSwipeView<ID: Hashable, Content: View>: View {
    let id: ID
    @Binding var revealed: ConversationSwipeReveal<ID>?
    let leading: ConversationSwipeAction?
    let trailing: ConversationSwipeAction?
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var dragOffset: CGFloat?
    @State private var pointerDrag: PointerDrag?

    private enum PointerDrag {
        case horizontal(lastOffset: CGFloat)
        case ignored
    }

    private let actionWidth: CGFloat = 86

    var body: some View {
        content()
            .background(InboxTheme.readerBackground)
            .simultaneousGesture(TapGesture().onEnded { close() })
            .highPriorityGesture(clickAndDrag)
            .offset(x: offset * direction)
            .background(alignment: offset > 0 ? .leading : .trailing) {
                if offset > 0, let leading {
                    button(leading)
                } else if offset < 0, let trailing {
                    button(trailing)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .background {
                SwipeEventSurface(
                    canStart: { pointerDrag == nil && canStart($0) },
                    move: move,
                    finish: finish,
                    isRevealed: { restingOffset != 0 },
                    dismiss: close
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .onDisappear {
                pointerDrag = nil
                dragOffset = nil
            }
    }

    private var direction: CGFloat { layoutDirection == .leftToRight ? 1 : -1 }
    private var offset: CGFloat { dragOffset ?? restingOffset }
    private var settleAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.18) }

    private var restingOffset: CGFloat {
        guard let revealed, revealed.rowID == id else { return 0 }
        switch revealed.edge {
        case .leading: return leading == nil ? 0 : actionWidth
        case .trailing: return trailing == nil ? 0 : -actionWidth
        }
    }

    private var clickAndDrag: some Gesture {
        DragGesture(minimumDistance: 9, coordinateSpace: .global)
            .onChanged { drag in
                let x = drag.translation.width
                switch pointerDrag {
                case nil:
                    guard dragOffset == nil, abs(x) > abs(drag.translation.height) * 1.35, canStart(x) else {
                        pointerDrag = .ignored
                        return
                    }
                    pointerDrag = .horizontal(lastOffset: x)
                    move(x)
                case .horizontal(let lastOffset):
                    pointerDrag = .horizontal(lastOffset: x)
                    move(x - lastOffset)
                case .ignored:
                    break
                }
            }
            .onEnded { _ in
                if case .horizontal = pointerDrag { finish(false) }
                pointerDrag = nil
            }
    }

    private func button(_ action: ConversationSwipeAction) -> some View {
        Button {
            close()
            action.perform()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: action.systemImage)
                    .font(.system(size: 14, weight: .medium))
                Text(action.title)
                    .font(.caption2.weight(.semibold))
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(action.tint)
            .padding(.horizontal, 5)
            .frame(width: actionWidth)
            .frame(maxHeight: .infinity)
            .background(action.tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(action.title)
        .accessibilityLabel(action.title)
        .disabled(dragOffset != nil)
        .accessibilityHidden(dragOffset != nil)
    }

    private func canStart(_ delta: CGFloat) -> Bool {
        guard isEnabled else { return false }
        if restingOffset != 0 { return true }
        return delta * direction > 0 ? leading != nil : trailing != nil
    }

    private func move(_ delta: CGFloat) {
        let start = offset
        if dragOffset == nil, let revealed, revealed.rowID != id {
            withAnimation(settleAnimation) { self.revealed = nil }
        }
        let minimum = trailing == nil ? 0 : -actionWidth
        let maximum = leading == nil ? 0 : actionWidth
        dragOffset = min(max(start + delta * direction, minimum), maximum)
    }

    private func finish(_ cancelled: Bool) {
        guard let dragOffset else { return }
        withAnimation(settleAnimation) {
            if !cancelled {
                if dragOffset >= actionWidth / 2, leading != nil {
                    revealed = ConversationSwipeReveal(rowID: id, edge: .leading)
                } else if dragOffset <= -actionWidth / 2, trailing != nil {
                    revealed = ConversationSwipeReveal(rowID: id, edge: .trailing)
                } else if revealed?.rowID == id {
                    revealed = nil
                }
            }
            self.dragOffset = nil
        }
    }

    private func close() {
        guard revealed?.rowID == id else { return }
        withAnimation(settleAnimation) { revealed = nil }
    }
}

// SwiftUI's drag gestures track a pressed pointer. Trackpad swipes arrive as phased scroll events.
private struct SwipeEventSurface: NSViewRepresentable {
    let canStart: (CGFloat) -> Bool
    let move: (CGFloat) -> Void
    let finish: (Bool) -> Void
    let isRevealed: () -> Bool
    let dismiss: () -> Void

    func makeNSView(context: Context) -> SwipeEventView { SwipeEventView() }

    func updateNSView(_ view: SwipeEventView, context: Context) {
        view.handlers = self
    }

    static func dismantleNSView(_ view: SwipeEventView, coordinator: ()) {
        SwipeEventMonitor.shared.remove(view)
        view.handlers = nil
    }
}

private final class SwipeEventView: NSView {
    var handlers: SwipeEventSurface?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            SwipeEventMonitor.shared.remove(self)
        } else {
            SwipeEventMonitor.shared.add(self)
        }
    }

    func contains(_ event: NSEvent) -> Bool {
        window?.windowNumber == event.windowNumber && !isHiddenOrHasHiddenAncestor &&
            visibleRect.contains(convert(event.locationInWindow, from: nil))
    }
}

@MainActor
private final class SwipeEventMonitor {
    static let shared = SwipeEventMonitor()

    private struct Gesture {
        weak var row: SwipeEventView?
        var horizontal: CGFloat = 0
        var vertical: CGFloat = 0
        var claimed = false
    }

    private let rows = NSHashTable<SwipeEventView>.weakObjects()
    private var monitor: Any?
    private var gesture: Gesture?
    private var momentumWindow: Int?

    func add(_ row: SwipeEventView) {
        rows.add(row)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .rightMouseDown]) {
            [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    func remove(_ row: SwipeEventView) {
        rows.remove(row)
        if gesture?.row === row { gesture = nil }
        guard rows.allObjects.isEmpty, let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        momentumWindow = nil
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        if event.type != .scrollWheel {
            dismissRevealedRow(in: event.windowNumber, unlessItContains: event)
            return event
        }

        if !event.momentumPhase.isEmpty {
            guard momentumWindow == event.windowNumber else { return event }
            if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                momentumWindow = nil
            }
            return nil
        }

        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            let cancelled = event.phase.contains(.cancelled)
            if gesture?.claimed == true {
                gesture?.row?.handlers?.finish(cancelled)
                momentumWindow = cancelled ? nil : event.windowNumber
            }
            gesture = nil
            return event
        }

        if event.phase.contains(.began) {
            if gesture?.claimed == true { gesture?.row?.handlers?.finish(true) }
            gesture = nil
            momentumWindow = nil
            if event.hasPreciseScrollingDeltas,
               event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty,
               let row = rows.allObjects.first(where: { $0.contains(event) }) {
                gesture = Gesture(row: row)
            }
        }

        guard event.phase.contains(.began) || event.phase.contains(.changed),
              var gesture, gesture.row?.window?.windowNumber == event.windowNumber,
              let handlers = gesture.row?.handlers else { return event }
        let deltaX = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
        if gesture.claimed {
            handlers.move(deltaX)
            return nil
        }

        gesture.horizontal += deltaX
        gesture.vertical += event.scrollingDeltaY
        let horizontal = abs(gesture.horizontal)
        let vertical = abs(gesture.vertical)
        if horizontal >= 6, horizontal > vertical * 1.35, handlers.canStart(gesture.horizontal) {
            gesture.claimed = true
            self.gesture = gesture
            handlers.move(gesture.horizontal)
            return nil
        }
        if vertical >= 6 || horizontal >= 16 {
            self.gesture = nil
            dismissRevealedRow(in: event.windowNumber)
        } else {
            self.gesture = gesture
        }
        return event
    }

    private func dismissRevealedRow(in windowNumber: Int, unlessItContains event: NSEvent? = nil) {
        guard let row = rows.allObjects.first(where: {
            $0.window?.windowNumber == windowNumber && $0.handlers?.isRevealed() == true
        }) else { return }
        if let event, row.contains(event) { return }
        row.handlers?.dismiss()
    }
}
