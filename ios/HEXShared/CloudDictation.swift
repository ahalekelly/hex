import Foundation

/// This fork dictates only in the cloud (`CloudTranscription`). Upstream's on-device engines
/// stay in the source but are never picked, and their settings are hidden.
nonisolated enum CloudDictation {
    /// Upstream's on-device speech settings (speech models, Live words, two-language
    /// dictation, the 14-language model) show only where this is true, and so does Labs › Meetings:
    /// it promises transcripts made on this iPhone, but would use dictation's cloud engine.
    static let showsOnDeviceSpeech = false

    /// Turns off every on-device speech feature that downloads or loads a model, or runs Live
    /// words, whatever an earlier install stored. The app and the keyboard call it as they
    /// launch, before anything reads these settings.
    static func turnOffOnDeviceSpeech() {
        KeyboardParakeetSettings().isEnabled = false
        MultilingualParakeetSettings().isEnabled = false
        CohereNanoSettings().isEnabled = false
        TwoLanguageDictationSettings().isEnabled = false
        ParakeetLiveWordsSettings().isEnabled = false
        let live = LiveDictationSettings()
        live.showsPreview = false
        live.typesIntoField = false
        // A handoff mark from Apple Speech failing in the keyboard would send dictation to Hex.
        LanguageSettings().clearKeyboardNeedsHex()
    }
}
