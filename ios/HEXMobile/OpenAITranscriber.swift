import Foundation

/// The app's transcriber (warm sessions, the Action Button, recordings in Hex): OpenAI, the
/// only engine this fork picks (`CloudDictation`). Nothing to get ready: a missing API key
/// fails the dictation with a message saying where to add it.
actor OpenAITranscriber: LocalTranscribing {
    nonisolated let engine: DictationEngine = .openAI
    private let language = LanguageSettings().effectiveDictationLanguage ?? "en-US"

    var languageName: String {
        Locale.current.localizedString(forIdentifier: language) ?? language
    }

    var languageIdentifier: String { language }

    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {}

    func transcribe(_ audioURL: URL) async throws -> String {
        try await transcribe(audioURL, vocabulary: [])
    }

    func transcribe(_ audioURL: URL, vocabulary: [String]) async throws -> String {
        try await OpenAITranscription.transcribe(
            audioURL,
            hints: vocabulary,
            language: OpenAITranscription.chosenLanguage()
        )
    }
}
