import Foundation
import os

/// Smart context autocorrect's model download that the keyboard starts and iOS carries out, so
/// an iPhone whose owner never opens Hex still gets the model. The keyboard only starts it, on
/// a background `URLSession` of its own, on Wi-Fi as Hex's automatic download is; it never
/// unpacks or compiles, which would not fit its memory. iOS hands the finished download to the
/// keyboard while it runs, and otherwise launches Hex in the background with the session's
/// events (`HexAppDelegate`). Either way it lands where `TypingLMInstaller` resumes a download
/// (`TypingLMModelStore.partialURL`), and Hex installs it then or when it next opens. A zip
/// the keyboard stored itself waits for Hex, so the keyboard also schedules a tiny wake
/// request on the session: finishing while no keyboard is connected, it makes iOS wake Hex.
nonisolated final class TypingLMBackgroundDownload: NSObject, URLSessionDownloadDelegate, Sendable {
    static let identifier = "\(KeyboardBridge.appGroup).typing-lm"
    private static let process = Bundle.main.bundleURL.pathExtension == "appex" ? "keyboard" : "app"

    private let eventsDelivered: @Sendable (URLSession) -> Void

    private init(eventsDelivered: @escaping @Sendable (URLSession) -> Void) {
        self.eventsDelivered = eventsDelivered
    }

    private static func session(eventsDelivered: @escaping @Sendable (URLSession) -> Void) -> URLSession {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        // Without it iOS invalidates an extension's background session as it is made.
        configuration.sharedContainerIdentifier = KeyboardBridge.appGroup
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.allowsCellularAccess = false
        configuration.allowsExpensiveNetworkAccess = false
        configuration.allowsConstrainedNetworkAccess = false
        return URLSession(
            configuration: configuration, delegate: TypingLMBackgroundDownload(eventsDelivered: eventsDelivered), delegateQueue: nil
        )
    }

    /// Made again after it becomes invalid: a task on an invalidated session raises.
    @MainActor private static var keyboardSession: URLSession {
        if let current { return current }
        let made = session { _ in }
        current = made
        return made
    }

    @MainActor private static var current: URLSession?

    /// Marks the session's wake requests (`requestWake`) apart from the model's download.
    private static let wakeRequest = "wake"
    /// In the App Group: when the keyboard last tried to start a download.
    static let keyboardStartedKey = "experiments.smartContextAutocorrect.keyboardDownloadStarted"
    /// In the App Group: when the keyboard first started a download of the model, until it is
    /// installed (`waitsForHex`).
    static let keyboardTryingSinceKey = "experiments.smartContextAutocorrect.keyboardTryingSince"
    /// A download that failed is tried again a day later, never on each appearance; after a
    /// day without the model, the keyboard asks to open Hex (`waitsForHex`).
    private static let retryInterval: TimeInterval = 86_400

    /// In the keyboard while the model isn't installed: at most once a day, starts the download
    /// unless the user removed it, a finished download waits for Hex, a download is already
    /// under way, or the iPhone lacks the room Hex needs to install it. A keyboard process
    /// that outlived a hand-off to Hex still lists the finished task as running, so a listed
    /// download counts only while the recorded state says it is under way.
    @MainActor
    static func startInKeyboard(now: Date = Date()) {
        guard let defaults = KeyboardBridge.sharedDefaults,
              now.timeIntervalSince1970 - defaults.double(forKey: keyboardStartedKey) >= retryInterval else { return }
        defaults.set(now.timeIntervalSince1970, forKey: keyboardStartedKey)
        guard !isRemovedByUser, TypingLMModelStore.downloadedArchiveDate() == nil, hasRoom else { return }
        if defaults.object(forKey: keyboardTryingSinceKey) == nil {
            defaults.set(now.timeIntervalSince1970, forKey: keyboardTryingSinceKey)
        }
        let session = keyboardSession
        let recordedDownloading = defaults.string(forKey: TypingLMModelStore.downloadStateKey) == "downloading"
        session.getAllTasks { tasks in
            guard !recordedDownloading || tasks.allSatisfy({ $0.taskDescription == Self.wakeRequest }) else {
                return TypingLMModelStore.log.notice("keyboard: a download is already under way")
            }
            let task = session.downloadTask(with: TypingLMModelStore.release.downloadURL)
            task.countOfBytesClientExpectsToReceive = TypingLMModelStore.release.bytes
            task.resume()
            TypingLMModelStore.recordDownload("downloading")
            TypingLMModelStore.log.notice("keyboard: started the download")
        }
    }

    /// Whether opening Hex would get the model the keyboard has been trying to get for a day
    /// (iOS held the download back, never woke Hex, cut its install short, or the download
    /// keeps failing): Hex installs a stored download on any connection, and on Wi-Fi
    /// (`onWiFi`, `KeyboardParakeetSettings.isUnmetered`) downloads it itself while open.
    static func waitsForHex(onWiFi: Bool, now: Date = Date()) -> Bool {
        guard let since = KeyboardBridge.sharedDefaults?.object(forKey: keyboardTryingSinceKey) as? Double,
              now.timeIntervalSince1970 - since >= retryInterval,
              TypingLMModelStore.installed() == nil, hasRoom else { return false }
        return onWiFi || TypingLMModelStore.downloadedArchiveDate() != nil
    }

    /// On each keyboard appearance while its download is under way or stored and the model
    /// isn't installed: connects to the session, so iOS hands over a download it finished
    /// while nothing was connected, and asks for a wake if a stored zip waits for Hex.
    @MainActor
    static func checkInInKeyboard() {
        guard FullKeyboardSettings().smartContextAutocorrect,
              KeyboardBridge.sharedDefaults?.string(forKey: TypingLMModelStore.downloadStateKey) == "downloading"
                || TypingLMModelStore.downloadedArchiveDate() != nil,
              TypingLMModelStore.installed() == nil else { return }
        requestWake(on: keyboardSession)
    }

    /// While the switch is on, a stored zip waits for Hex and no wake request is pending,
    /// schedules one `wakeDelay` from now. Hex woken by it installs the zip (`HexAppDelegate`);
    /// a keyboard connected when it finishes schedules the next, further apart the longer the
    /// zip waits. A request is pending until its begin date: one finishing, and one iOS handed
    /// to Hex, still read as running in this process.
    @MainActor
    private static func requestWake(on session: URLSession) {
        guard FullKeyboardSettings().smartContextAutocorrect, TypingLMModelStore.installed() == nil,
              let stored = TypingLMModelStore.downloadedArchiveDate() else { return }
        session.getAllTasks { tasks in
            let now = Date()
            guard !tasks.contains(where: {
                $0.taskDescription == Self.wakeRequest && ($0.earliestBeginDate ?? .distantPast) > now
            }) else { return }
            let delay = Self.wakeDelay(waited: now.timeIntervalSince(stored))
            var request = URLRequest(url: TypingLMModelStore.release.downloadURL)
            request.httpMethod = "HEAD"
            let task = session.downloadTask(with: request)
            task.taskDescription = Self.wakeRequest
            task.earliestBeginDate = now.addingTimeInterval(delay)
            task.countOfBytesClientExpectsToSend = 200
            task.countOfBytesClientExpectsToReceive = 2_000
            task.resume()
            TypingLMModelStore.log.notice("\(Self.process, privacy: .public): wake request in \(Int(delay)) s")
        }
    }

    /// Two minutes, or a quarter of the time the zip has waited: about thirty requests in its
    /// first day, then a few a day, on an iPhone where iOS never wakes Hex.
    private static func wakeDelay(waited: TimeInterval) -> TimeInterval {
        max(120, waited / 4)
    }

    /// Whether the iPhone has the room Hex needs to install the model.
    private static var hasRoom: Bool {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let free = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        return (free ?? 0) >= TypingLMModelStore.freeSpaceNeeded
    }

    /// In Hex, woken for the keyboard's session: takes its events, then lets the session go so a
    /// keyboard can start the next download, and calls `delivered`.
    static func finishInApp(delivered: @escaping @Sendable () -> Void) {
        _ = session { session in
            session.finishTasksAndInvalidate()
            delivered()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let log = TypingLMModelStore.log
        let process = Self.process
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        if downloadTask.taskDescription == Self.wakeRequest {
            log.notice("\(process, privacy: .public): wake request done, HTTP \(status)")
            if process == "keyboard" { Task { @MainActor in Self.requestWake(on: session) } }
            return
        }
        guard status == 200 else {
            TypingLMModelStore.recordDownload("failed:http\(status)")
            return log.error("\(process, privacy: .public): download failed with HTTP \(status)")
        }
        // A captive portal's page also comes with 200; stored, it would replace Hex's partial download.
        let bytes = (try? location.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) ?? 0
        guard bytes == TypingLMModelStore.release.bytes else {
            TypingLMModelStore.recordDownload("failed:size")
            return log.error("\(process, privacy: .public): download has \(bytes) bytes, not the release's")
        }
        guard TypingLMModelStore.installed() == nil, !Self.isRemovedByUser else {
            return log.notice("\(process, privacy: .public): download finished, model installed or removed meanwhile")
        }
        let fm = FileManager.default
        let partial = TypingLMModelStore.partialURL()
        do {
            try TypingLMModelStore.prepareRoot()
            if fm.fileExists(atPath: partial.path) { try fm.removeItem(at: partial) }
            try fm.moveItem(at: location, to: partial)
            TypingLMModelStore.recordDownload("stored")
            log.notice("\(process, privacy: .public): download finished and stored")
            if process == "keyboard" { Task { @MainActor in Self.requestWake(on: session) } }
        } catch {
            log.error("\(process, privacy: .public): could not store the download: \(error, privacy: .public)")
        }
    }

    private static var isRemovedByUser: Bool {
        KeyboardBridge.sharedDefaults?.bool(forKey: TypingLMModelStore.removedByUserKey) == true
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        guard task.taskDescription != Self.wakeRequest else {
            return TypingLMModelStore.log.error("\(Self.process, privacy: .public): wake request failed: \(error, privacy: .public)")
        }
        TypingLMModelStore.recordDownload("failed:url\((error as NSError).code)")
        TypingLMModelStore.log.error("\(Self.process, privacy: .public): download failed: \(error, privacy: .public)")
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        Task { @MainActor in
            if Self.current === session { Self.current = nil }
        }
        guard let error else { return }
        TypingLMModelStore.log.error("\(Self.process, privacy: .public): session invalid: \(error, privacy: .public)")
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        eventsDelivered(session)
    }
}
