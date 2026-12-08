import Foundation

/// In-keyboard dictation's transcription: the cloud provider picked in Settings › Dictation, in
/// place of upstream's on-device `KeyboardTranscription` (`CloudDictation`).
enum KeyboardCloudTranscription {
    /// The transcript, the language the pipeline formats it in, and the engine's name for logs.
    static func transcribe(_ url: URL, hints: [String], audioSeconds: Double) async throws -> (String, SpeechLanguage, String) {
        let settings = LanguageSettings()
        let cloud = CloudTranscriptionSettings()
        let started = Date()
        let (text, heard) = try await CloudTranscription.transcribe(url, hints: hints, verbatim: KeyboardBridge().style == .verbatim)
        let engine = cloud.provider == .mai ? cloud.provider.name : "\(cloud.provider.name) \(cloud.openRouterModel)"
        let timing = String(format: "transcribe=%.2f s audio=%.1f s", Date().timeIntervalSince(started), audioSeconds)
        KeyboardProbeLog.shared.write("\(engine): \(timing) \(KeyboardProbeLog.memory())")
        let spoken = CloudTranscription.language(heard: heard, current: settings.effectiveDictationLanguage ?? "en-US", settings: settings)
        let language = SpeechLanguage(locale: Locale(identifier: spoken), module: .speech)
        // Settings' Translate what I say checks the pair the keyboard translates.
        DictationTranslationSettings().noteKeyboardDictation(in: language.identifier, languages: settings)
        return (text, language, engine)
    }
}
