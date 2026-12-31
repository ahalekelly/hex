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

/// One key: a secure field and Save until it is saved, then Remove. Save stores a key only once
/// the provider takes it.
private struct CloudKeyRow: View {
    let slot: CloudKey
    let title: String
    let detail: String?
    @State private var saved = false
    @State private var checking = false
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
                        .disabled(checking)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 38)
                        .background(HexTheme.layer01, in: RoundedRectangle(cornerRadius: HexTheme.controlRadius, style: .continuous))
                    Button(String(localized: "Save"), action: save)
                        .disabled(trimmedDraft.isEmpty || checking)
                        .opacity(checking ? 0 : 1)
                        .overlay { if checking { ProgressView() } }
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

    /// The row's detail: the check, when a spent free key refills, Saved, else what the key is for.
    private var status: String? {
        if checking { return String(localized: "Checking with \(slot.provider.name)…") }
        if saved, let until = MAIQuota().spentUntil(slot) {
            return String(localized: "Free minutes used up until \(until.formatted(date: .abbreviated, time: .omitted)).")
        }
        return saved ? String(localized: "Saved.") : detail
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save() {
        let key = trimmedDraft
        guard !key.isEmpty, !checking else { return }
        checking = true
        error = nil
        Task {
            defer { checking = false }
            do {
                try await CloudTranscription.check(key, provider: slot.provider)
            } catch CloudTranscriptionFailure.rejectedKey(.mai) {
                error = String(localized: "MAI-Transcribe rejected this key. Check that you copied all of it and that its Azure resource is in West US 2.")
                return
            } catch CloudTranscriptionFailure.rejectedKey(.openRouter) {
                error = String(localized: "OpenRouter rejected this key. Check that you copied all of it.")
                return
            } catch {
                self.error = String(localized: "Hex couldn't check this key with \(slot.provider.name). Check your connection and try again.")
                return
            }
            update {
                try slot.save(key)
                draft = ""
            }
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
