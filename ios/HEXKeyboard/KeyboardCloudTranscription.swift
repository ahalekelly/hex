import Foundation

/// In-keyboard dictation's transcription: OpenAI, in place of upstream's on-device
/// `KeyboardTranscription` (`CloudDictation`).
enum KeyboardCloudTranscription {
    /// The transcript, the language the pipeline formats it in, and the engine's name for logs.
    static func transcribe(_ url: URL, hints: [String], audioSeconds: Double) async throws -> (String, SpeechLanguage, String) {
        let settings = LanguageSettings()
        let started = Date()
        let text = try await OpenAITranscription.transcribe(
            url,
            hints: hints,
            language: OpenAITranscription.chosenLanguage(settings)
        )
        let timing = String(format: "transcribe=%.2f s audio=%.1f s", Date().timeIntervalSince(started), audioSeconds)
        KeyboardProbeLog.shared.write("openai: \(timing) \(KeyboardProbeLog.memory())")
        let language = SpeechLanguage(locale: Locale(identifier: settings.effectiveDictationLanguage ?? "en-US"), module: .speech)
        // Settings' Translate what I say checks the pair the keyboard translates.
        DictationTranslationSettings().noteKeyboardDictation(in: language.identifier, languages: settings)
        return (text, language, DictationEngine.openAI.displayName)
    }
}
