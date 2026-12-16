import Foundation

/// An in-keyboard recording the cloud provider couldn't transcribe for a reason that may pass
/// (offline, rate limited, unavailable, timed out), kept so the keyboard's Retry sends it again
/// without recording again (`KeyboardDictationBlock.retry`), by itself once the iPhone is back
/// online after an offline failure while the field it was recorded in is still the one
/// typed in. One at most: a new recording, the notice's ✕ or an hour from its first failure
/// drops it. The file stays in the keyboard's temporary folder, as
/// `KeyboardInterruptedRecording`'s does.
nonisolated struct KeyboardKeptRecording: Codable, Equatable, Sendable {
    let fileName: String
    let seconds: TimeInterval
    /// What the failure said, shown again beside Retry when the keyboard next opens.
    let message: String
    /// It failed for want of a connection: the keyboard retries it once one returns.
    let offline: Bool
    /// The field it was recorded in (`UITextDocumentProxy.documentIdentifier`), when UIKit named it.
    let document: UUID?
    /// When it first failed; retrying keeps this, so the hour runs from the recording.
    let at: TimeInterval

    static let keptFor: TimeInterval = 60 * 60
    private static let key = "keyboard.keptRecording"
    private static var defaults: UserDefaults? { KeyboardBridge.sharedDefaults }

    var url: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
    }

    /// Keeps `url` in place of any earlier kept recording.
    static func keep(_ url: URL, seconds: TimeInterval, message: String, offline: Bool, document: UUID?, since at: TimeInterval) {
        discard()
        let record = Self(fileName: url.lastPathComponent, seconds: seconds, message: message, offline: offline, document: document, at: at)
        if let data = try? JSONEncoder().encode(record) {
            defaults?.set(data, forKey: key)
        }
    }

    /// The kept recording, if it hasn't expired.
    static var pending: Self? {
        guard let data = defaults?.data(forKey: key),
              let record = try? JSONDecoder().decode(Self.self, from: data),
              Date().timeIntervalSince1970 - record.at < keptFor else { return nil }
        return record
    }

    /// The kept recording, forgotten so a retry owns its file.
    static func take() -> Self? {
        guard let record = pending else {
            discard()
            return nil
        }
        discardRecord()
        return record
    }

    static func discard() {
        if let data = defaults?.data(forKey: key), let record = try? JSONDecoder().decode(Self.self, from: data) {
            try? FileManager.default.removeItem(at: record.url)
        }
        discardRecord()
    }

    private static func discardRecord() {
        if defaults?.object(forKey: key) != nil {
            defaults?.removeObject(forKey: key)
        }
    }
}
