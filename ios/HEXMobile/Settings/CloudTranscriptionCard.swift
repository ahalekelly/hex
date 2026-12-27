import SwiftUI

/// Settings › Dictation's cloud transcription: the provider, its keys (saved to the keychain
/// the keyboard shares, never shown again) and OpenRouter's model.
struct CloudTranscriptionCard: View {
    @State private var provider = CloudTranscriptionSettings().provider
    @State private var model = CloudTranscriptionSettings().openRouterModel
    @State private var censorsSwears = CloudTranscriptionSettings().censorsSwears
    @State private var models: [OpenRouterTranscription.Model] = []
    @State private var modelsError: String?

    var body: some View {
        SettingsCard {
            SettingsAdaptiveRow(
                title: String(localized: "Transcription"),
                detail: String(localized: "With your own key, kept in this iPhone's keychain.")
            ) {
                SettingsSegments(items: CloudProvider.allCases, selected: provider, label: \.name) { picked in
                    provider = picked
                    CloudTranscriptionSettings().provider = picked
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            SettingsDivider()

            switch provider {
            case .mai:
                CloudKeyRow(
                    slot: .maiFree,
                    title: String(localized: "Free key (F0)"),
                    detail: String(localized: "Optional. Tried first, until its monthly minutes run out.")
                )
                SettingsDivider()
                CloudKeyRow(
                    slot: .maiPaid,
                    title: String(localized: "Paid key (S0)"),
                    detail: String(localized: "Azure Speech in West US 2.")
                )
                SettingsDivider()
                SettingsToggleRow(
                    title: String(localized: "Censor swears"),
                    detail: String(localized: "Writes them as ****"),
                    isOn: $censorsSwears
                )
                .onChange(of: censorsSwears) { CloudTranscriptionSettings().censorsSwears = censorsSwears }
            case .openRouter:
                CloudKeyRow(slot: .openRouter, title: String(localized: "OpenRouter key"), detail: nil)
                SettingsDivider()
                modelRow
            }
        }
        .task {
            guard !OnboardingFixture.isSnapshot else { return }
            do {
                models = try await OpenRouterTranscription.models()
            } catch {
                modelsError = String(localized: "Couldn't load OpenRouter's models: \(error.localizedDescription)")
            }
        }
    }

    private var modelRow: some View {
        HStack(spacing: 12) {
            SettingsRowLabel(title: String(localized: "Model"), detail: modelsError ?? String(localized: "Only providers that keep no data"))
            Spacer(minLength: 8)
            Menu {
                ForEach(models) { candidate in
                    Button {
                        model = candidate.id
                        CloudTranscriptionSettings().openRouterModel = candidate.id
                    } label: {
                        if candidate.id == model {
                            Label(candidate.name, systemImage: "checkmark")
                        } else {
                            Text(candidate.name)
                        }
                    }
                }
            } label: {
                SettingsMenuValue(value: models.first { $0.id == model }?.name ?? model)
            }
            .disabled(models.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 50)
    }
}

/// One key: a secure field and Save until it is saved, then Remove.
private struct CloudKeyRow: View {
    let slot: CloudKey
    let title: String
    let detail: String?
    @State private var saved = false
    @State private var draft = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                SettingsRowLabel(title: title, detail: status)
                Spacer(minLength: 8)
                if saved {
                    Button(String(localized: "Remove")) { update { try slot.remove() } }
                }
            }
            if !saved {
                HStack(spacing: 10) {
                    SecureField(String(localized: "Paste key"), text: $draft)
                        .font(.callout)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(save)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 38)
                        .background(HexTheme.layer01, in: RoundedRectangle(cornerRadius: HexTheme.controlRadius, style: .continuous))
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
        .onAppear { update {} }
    }

    /// The row's detail: when a spent free key refills, else what the key is for.
    private var status: String? {
        if saved, let until = MAIQuota().spentUntil(slot) {
            return String(localized: "Free minutes used up until \(until.formatted(date: .abbreviated, time: .omitted)).")
        }
        return saved ? String(localized: "Saved.") : detail
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save() {
        guard !trimmedDraft.isEmpty else { return }
        let key = trimmedDraft
        update {
            try slot.save(key)
            draft = ""
        }
    }

    /// Runs a keychain change, then shows what the keychain holds.
    private func update(_ change: () throws -> Void) {
        do {
            try change()
            saved = try slot.read() != nil
            error = nil
        } catch {
            self.error = UserFacingError.message(for: error, context: .transcription)
        }
    }
}
