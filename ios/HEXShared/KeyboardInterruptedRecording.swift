import Foundation

/// The in-keyboard recording under way or being transcribed, noted from its first audio until its
/// text is in or held for the next keyboard (`KeyboardHeldDictation`). iOS may end a keyboard at
/// any point, soonest once it is off screen; the next one then finds this record and transcribes
/// the file it names, in the keyboard's temporary folder (`KeyboardLocalDictation`).
nonisolated struct KeyboardInterruptedRecording: Codable, Equatable, Sendable {
    let jobID: String
    /// The recording's file name in the keyboard's temporary folder.
    let fileName: String
    let document: UUID?
    /// Whether the keyboard closed or ended while it recorded, rather than while its text was
    /// worked out.
    let cutShort: Bool
    let at: TimeInterval
    /// How many keyboards have started transcribing it after the one that recorded it.
    var recoveries = 0

    /// Transcribing it may be what ends the keyboard, which would then never stay open.
    static let maximumRecoveries = 3
    /// How long a later keyboard still transcribes a recording an earlier one left; after
    /// that it is deleted unheard.
    static let keptFor: TimeInterval = 24 * 60 * 60
    private static let key = "keyboard.interruptedRecording"

    var url: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
    }

    func isExpired(at now: TimeInterval) -> Bool {
        now - at > Self.keptFor
    }

    /// The one recording left, if any: a newer one takes its place.
    static func load(defaults: UserDefaults? = KeyboardBridge.sharedDefaults) -> Self? {
        guard let data = defaults?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(defaults: UserDefaults? = KeyboardBridge.sharedDefaults) {
        if let data = try? JSONEncoder().encode(self) {
            defaults?.set(data, forKey: Self.key)
        }
    }

    /// Forgets `jobID`'s recording and deletes its file; another job's is left alone.
    static func clear(jobID: String, defaults: UserDefaults? = KeyboardBridge.sharedDefaults) {
        guard let record = load(defaults: defaults), record.jobID == jobID else { return }
        try? FileManager.default.removeItem(at: record.url)
        forget(jobID: jobID, defaults: defaults)
    }

    /// Forgets `jobID`'s recording, whose file `KeyboardKeptRecording` now has.
    static func forget(jobID: String, defaults: UserDefaults? = KeyboardBridge.sharedDefaults) {
        guard load(defaults: defaults)?.jobID == jobID else { return }
        defaults?.removeObject(forKey: key)
    }

    /// What the keyboard says for a few seconds beside a dictation it offers that the keyboard
    /// closing cut short: where it stopped, and why.
    static func note(stoppedAfter seconds: TimeInterval) -> (title: String, detail: String) {
        let whole = max(0, Int(seconds))
        let point = String(format: "%d:%02d", whole / 60, whole % 60)
        return (
            String(localized: "Stopped at \(point)"),
            String(localized: "The keyboard was closed")
        )
    }
}
