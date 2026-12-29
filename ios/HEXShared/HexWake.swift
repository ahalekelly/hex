import Foundation

/// Gets Hex launched in the background about once a day on an iPhone where only the keyboard
/// is used, because MetricKit hands a keyboard's crash reports to Hex alone (`DiagnosticReports`).
/// The keyboard schedules a tiny discretionary download on a background session of its own; when
/// it finishes with no keyboard connected, iOS wakes Hex with the session's events
/// (`HexAppDelegate`). A `BGProcessingTask` would run only for an app recently used in the foreground.
nonisolated final class HexWake: NSObject, URLSessionDownloadDelegate, Sendable {
    static let identifier = "\(KeyboardBridge.appGroup).hex-wake"
    private static let requestedKey = "diagnostics.hexWake.requested"
    /// When iOS last woke Hex for this, in the App Group; sent in memory reports.
    static let wokenKey = "diagnostics.hexWake.woken"
    private static let interval: TimeInterval = 86_400

    private let eventsDelivered: @Sendable (URLSession) -> Void

    private init(eventsDelivered: @escaping @Sendable (URLSession) -> Void) {
        self.eventsDelivered = eventsDelivered
    }

    private static func session(eventsDelivered: @escaping @Sendable (URLSession) -> Void) -> URLSession {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        // Without it iOS invalidates an extension's background session as it is made.
        configuration.sharedContainerIdentifier = KeyboardBridge.appGroup
        configuration.sessionSendsLaunchEvents = true
        // Lets iOS wait for power and Wi-Fi. A request it never ran expires before the next is
        // made, so no two overlap: a second wake while Hex holds the first's session would go to it.
        configuration.isDiscretionary = true
        configuration.timeoutIntervalForResource = 20 * 3600
        return URLSession(configuration: configuration, delegate: HexWake(eventsDelivered: eventsDelivered), delegateQueue: nil)
    }

    /// In the keyboard, at most once a day. An hour out, so the keyboard has likely closed and
    /// iOS wakes Hex rather than handing the result to it. The session is let go at once, so
    /// none is left to go invalid under a later request.
    static func requestIfDue(defaults: UserDefaults, now: Date = Date()) {
        guard now.timeIntervalSince1970 - defaults.double(forKey: requestedKey) >= interval else { return }
        defaults.set(now.timeIntervalSince1970, forKey: requestedKey)
        var request = URLRequest(url: TypingLMModelStore.release.downloadURL)
        request.httpMethod = "HEAD"
        let keyboardSession = session { _ in }
        let task = keyboardSession.downloadTask(with: request)
        task.earliestBeginDate = now.addingTimeInterval(3600)
        task.countOfBytesClientExpectsToSend = 200
        task.countOfBytesClientExpectsToReceive = 2_000
        task.resume()
        keyboardSession.finishTasksAndInvalidate()
    }

    /// In Hex, woken for this session: records the wake, takes the session's events, then lets
    /// the session go and calls `delivered`.
    static func finishInApp(delivered: @escaping @Sendable () -> Void) {
        KeyboardBridge.sharedDefaults?.set(Date().timeIntervalSince1970, forKey: wokenKey)
        _ = session { session in
            session.finishTasksAndInvalidate()
            delivered()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        eventsDelivered(session)
    }
}
