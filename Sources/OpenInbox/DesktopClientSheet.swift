import SwiftUI

struct DesktopClientSheet: View {
    let connect: (GoogleClientConfiguration) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var identifier = ""
    @State private var secret = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Add Gmail").font(.title2.weight(.semibold))
            Text("Use a Desktop app client from your Google Cloud project.")
                .foregroundStyle(.secondary)
            TextField("Client ID", text: $identifier)
                .textFieldStyle(.roundedBorder)
            SecureField("Client secret", text: $secret)
                .textFieldStyle(.roundedBorder)
            if let problem { Text(problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Continue in Browser") {
                    do {
                        let configuration = try GoogleClientConfiguration.desktop(clientID: identifier, secret: secret)
                        dismiss()
                        connect(configuration)
                    } catch {
                        problem = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(identifier.isEmpty || secret.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 430)
    }
}
