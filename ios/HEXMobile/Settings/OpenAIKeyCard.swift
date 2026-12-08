import SwiftUI

/// Settings › Dictation's OpenAI API key, which every dictation needs (`OpenAITranscription`).
/// Saved to the keychain the keyboard shares (`OpenAIKey`); never shown again once saved.
struct OpenAIKeyCard: View {
    @State private var saved = false
    @State private var draft = ""
    @State private var error: String?

    var body: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    SettingsRowLabel(
                        title: String(localized: "OpenAI API key"),
                        detail: saved
                            ? String(localized: "Saved. Hex sends each recording to OpenAI to transcribe it.")
                            : String(localized: "Hex sends each recording to OpenAI to transcribe it.")
                    )
                    Spacer(minLength: 8)
                    if saved {
                        Button(String(localized: "Remove")) { update { try OpenAIKey.remove() } }
                    }
                }

                if !saved {
                    HStack(spacing: 10) {
                        SecureField("sk-…", text: $draft)
                            .font(.callout)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .onSubmit(save)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 38)
                            .background(
                                HexTheme.layer01,
                                in: RoundedRectangle(cornerRadius: HexTheme.controlRadius, style: .continuous)
                            )
                        Button(String(localized: "Save"), action: save)
                            .disabled(trimmedDraft.isEmpty)
                    }
                }

                if let error {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(HexTheme.danger)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .onAppear { update {} }
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save() {
        guard !trimmedDraft.isEmpty else { return }
        let key = trimmedDraft
        update {
            try OpenAIKey.save(key)
            draft = ""
        }
    }

    /// Runs a keychain change, then shows what the keychain holds.
    private func update(_ change: () throws -> Void) {
        do {
            try change()
            saved = try OpenAIKey.read() != nil
            error = nil
        } catch {
            self.error = UserFacingError.message(for: error, context: .transcription)
        }
    }
}
