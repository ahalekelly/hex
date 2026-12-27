import Foundation

/// Gets Hex woken in the background about once a day without the keyboard, which can no longer
/// ask (`HexWake`) once iOS has dropped it from the enabled keyboards, as it can while an
/// update installs. Swiping Hex away cancels the request until Hex next opens or is woken.
nonisolated final class HexOwnWake: NSObject, URLSessionDownloadDelegate, Sendable {
    static let shared = HexOwnWake()
    /// Not `HexWake.identifier`: only one process at a time may use a background session.
    static let identifier = "\(KeyboardBridge.appGroup).hex-own-wake"
    /// Under a day, so a wake iOS held until the iPhone charged doesn't push the next one later.
    private static let interval: TimeInterval = 20 * 3600

    /// Made once per process: a second one would leave events going to the first.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = true
        return URLSession(configuration: configuration, delegate: shared, delegateQueue: nil)
    }()

    /// While a wake has a use (sharing is on, or Hex may notify of a removed keyboard), asks for
    /// the next unless one is pending. Also connects to the session, which then delivers a
    /// finished request's events.
    func requestNext() async {
        let pending = await Self.session.allTasks.contains { $0.state != .completed }
        guard !pending else { return }
        if !KeyboardMemoryReports().isEnabled, await !KeyboardRemoval.canNotify() { return }
        var request = URLRequest(url: TypingLMModelStore.release.downloadURL)
        request.httpMethod = "HEAD"
        let task = Self.session.downloadTask(with: request)
        task.earliestBeginDate = Date().addingTimeInterval(Self.interval)
        task.countOfBytesClientExpectsToSend = 200
        task.countOfBytesClientExpectsToReceive = 2_000
        task.resume()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

    /// Also reached with Hex open, when iOS has no need to wake it.
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        Task { await requestNext() }
    }
}
