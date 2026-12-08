import SwiftUI

struct ThreadLabelSelection: Identifiable {
    let labels: [DisplayLabel]
    let subject: String
    let initial: [String: LabelMembership]
    let isMove: Bool
    let save: ([String], [String]) async throws -> Void
    let id = UUID()
}

enum LabelMembership {
    case none, partial, all
}

struct ThreadLabelSheet: View {
    let data: ThreadLabelSelection
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""
    @State private var changes: [String: Bool] = [:]
    @State private var destination: String?
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(data.isMove ? "Move Conversation" : "Conversation Labels")
                .font(.title2.weight(.semibold))
            Text(data.subject).foregroundStyle(.secondary).lineLimit(1)
            TextField("Find a label", text: $filter)
                .textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(matchingLabels) { label in
                        choice(label)
                    }
                    if matchingLabels.isEmpty {
                        Text("No matching labels")
                            .foregroundStyle(.secondary)
                            .padding(8)
                    }
                }
            }
            .frame(minHeight: 160, maxHeight: 265)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button(data.isMove ? "Move" : "Apply") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || (data.isMove ? destination == nil : changes.isEmpty))
            }
        }
        .padding(20)
        .frame(width: 415)
    }

    private var matchingLabels: [DisplayLabel] {
        filter.isEmpty ? data.labels : data.labels.filter { $0.title.localizedStandardContains(filter) }
    }

    private func choice(_ label: DisplayLabel) -> some View {
        let membership = changes[label.id].map { $0 ? LabelMembership.all : .none } ?? data.initial[label.id] ?? .none
        let chosen = data.isMove ? destination == label.id : membership == .all
        let mixed = !data.isMove && membership == .partial
        return Button {
            if data.isMove {
                destination = label.id
            } else {
                let next = !chosen
                let original = data.initial[label.id] ?? .none
                changes[label.id] = (original == .all && next) || (original == .none && !next) ? nil : next
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: choiceIcon(chosen: chosen, mixed: mixed))
                    .foregroundStyle(chosen || mixed ? InboxTheme.accent : .secondary)
                LabelPill(item: label)
                Spacer(minLength: 5)
                if mixed { Text("Some messages").foregroundStyle(.secondary).font(.caption) }
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .disabled(saving)
    }

    private func choiceIcon(chosen: Bool, mixed: Bool) -> String {
        if data.isMove { return chosen ? "largecircle.fill.circle" : "circle" }
        if mixed { return "minus.square" }
        return chosen ? "checkmark.square.fill" : "square"
    }

    private func save() {
        let add = data.isMove ? [destination].compactMap { $0 } : changes.filter { $0.value }.map(\.key).sorted()
        let remove = data.isMove ? [] : changes.filter { !$0.value }.map(\.key).sorted()
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await data.save(add, remove)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct GmailLabelStyle {
    let textColor: String?
    let backgroundColor: String?
    let sidebarVisibility: String?
    let messageVisibility: String?
}

struct LabelEditRequest: Identifiable {
    let title: String
    let name: String
    let label: GmailLabel?
    let save: (String, GmailLabelStyle?) async throws -> Void
    let id = UUID()
}

struct LabelDetailsSheet: View {
    let request: LabelEditRequest
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var backgroundColor: String?
    @State private var sidebarVisibility: String
    @State private var messageVisibility: String
    @State private var saving = false
    @State private var error: String?

    init(request: LabelEditRequest) {
        self.request = request
        _name = State(initialValue: request.name)
        _backgroundColor = State(initialValue: request.label?.color?.backgroundColor)
        _sidebarVisibility = State(initialValue: request.label?.labelListVisibility ?? "labelShow")
        _messageVisibility = State(initialValue: request.label?.messageListVisibility ?? "show")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(request.title).font(.title2.weight(.semibold))
            TextField("Label name", text: $name)
                .textFieldStyle(.roundedBorder)
            if request.label != nil {
                Picker("Show in sidebar", selection: $sidebarVisibility) {
                    Text("Always").tag("labelShow")
                    Text("When unread").tag("labelShowIfUnread")
                    Text("Under More Labels").tag("labelHide")
                }
                Picker("Show on conversations", selection: $messageVisibility) {
                    Text("Show").tag("show")
                    Text("Hide").tag("hide")
                }
                Text("Gmail label color").font(.callout.weight(.semibold))
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(22), spacing: 5), count: 13), spacing: 5) {
                    ForEach(GmailLabel.Color.palette, id: \.self) { hex in
                        Button { backgroundColor = hex } label: {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color(gmailHex: hex) ?? .clear)
                                .frame(width: 21, height: 21)
                                .overlay {
                                    if backgroundColor == hex {
                                        Image(systemName: "checkmark")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(Color(gmailHex: readableText(on: hex)) ?? .black)
                                    }
                                }
                                .overlay {
                                    RoundedRectangle(cornerRadius: 4)
                                        .strokeBorder(.secondary.opacity(0.25), lineWidth: 1)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Gmail color \(hex)")
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(request.label == nil ? "Create" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 410)
    }

    private func save() {
        let updatedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let changedColor = backgroundColor != request.label?.color?.backgroundColor ? backgroundColor : nil
        let style = request.label.map { original in
            GmailLabelStyle(
                textColor: changedColor.map(readableText(on:)),
                backgroundColor: changedColor,
                sidebarVisibility: sidebarVisibility == (original.labelListVisibility ?? "labelShow") ? nil : sidebarVisibility,
                messageVisibility: messageVisibility == (original.messageListVisibility ?? "show") ? nil : messageVisibility
            )
        }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await request.save(updatedName, style)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func readableText(on hex: String) -> String {
        let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
        let components = [16, 8, 0].map { shift in
            let value = Double((value >> shift) & 255) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * components[0] + 0.7152 * components[1] + 0.0722 * components[2]
        return luminance > 0.179 ? "#000000" : "#ffffff"
    }
}

extension Color {
    init?(gmailHex: String?) {
        guard let gmailHex, gmailHex.hasPrefix("#"), gmailHex.count == 7,
              let rgb = UInt32(gmailHex.dropFirst(), radix: 16) else { return nil }
        self.init(
            red: Double((rgb >> 16) & 255) / 255,
            green: Double((rgb >> 8) & 255) / 255,
            blue: Double(rgb & 255) / 255
        )
    }
}
