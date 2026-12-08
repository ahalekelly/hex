import Foundation

/// The app's transcriber (warm sessions, the Action Button, recordings in Hex): the cloud
/// provider picked in Settings › Dictation, the only engine this fork picks (`CloudDictation`).
/// Nothing to get ready; recording without a key is refused before it starts.
actor CloudTranscriber: LocalTranscribing {
    nonisolated let engine: DictationEngine = .cloud
    private let language = LanguageSettings().effectiveDictationLanguage ?? "en-US"

    var languageName: String {
        Locale.current.localizedString(forIdentifier: language) ?? language
    }

    var languageIdentifier: String { language }

    nonisolated var notReadyReason: (any Error)? { CloudTranscription.keyProblem() }

    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {}

    func transcribe(_ audioURL: URL) async throws -> String {
        try await transcribe(audioURL, vocabulary: [])
    }

    func transcribe(_ audioURL: URL, vocabulary: [String]) async throws -> String {
        try await transcription(audioURL, vocabulary: vocabulary).text
    }

    func transcription(_ audioURL: URL, vocabulary: [String]) async throws -> (text: String, heard: String?) {
        try await CloudTranscription.transcribe(audioURL, hints: vocabulary, verbatim: KeyboardBridge().style == .verbatim)
    }
}
