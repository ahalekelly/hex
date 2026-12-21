import Foundation
import UIKit
import WebKit

/// Phone test, not for release: keeps a recording going while the keyboard is off screen and logs
/// each second whether audio still arrives, trying each `Mode` in turn. The log holds figures
/// only: `Library/Caches/hidden-recording-test.log` in the App Group.
@MainActor
final class HiddenRecordingTest {
    enum Mode: Int, CaseIterable {
        /// WebKit as it comes.
        case plain
        /// WebKit's private setting that mutes a hidden page's microphone, turned off.
        case unmuted
        /// `unmuted`, with an expiring activity asking iOS not to suspend the keyboard.
        case unmutedWithActivity
    }

    static let limit: TimeInterval = 120
    /// The recording going on off screen, kept alive here if iOS frees its keyboard.
    private(set) static var current: HiddenRecordingTest?

    private static var runs: Int {
        get { UserDefaults.standard.integer(forKey: "hiddenRecordingTestRuns") }
        set { UserDefaults.standard.set(newValue, forKey: "hiddenRecordingTestRuns") }
    }

    static var mode: Mode { Mode.allCases[runs % Mode.allCases.count] }

    let dictation: KeyboardLocalDictation
    private let capture: KeyboardWebCapture
    private let mode = HiddenRecordingTest.mode
    private let hiddenAt = Date().timeIntervalSince1970
    private var lastTick = Date().timeIntervalSince1970
    private var timer: Timer?
    private var buffers = 0
    private var silentBuffers = 0
    private var peak: Float = 0
    private var lastCapturedAt: TimeInterval?
    private var longestGap: TimeInterval = 0
    private let activityEnd = DispatchSemaphore(value: 0)

    static func begin(_ dictation: KeyboardLocalDictation, capture: KeyboardWebCapture) {
        current = HiddenRecordingTest(dictation, capture: capture)
    }

    private init(_ dictation: KeyboardLocalDictation, capture: KeyboardWebCapture) {
        self.dictation = dictation
        self.capture = capture
        Self.log("hidden, mode \(mode), process \(ProcessInfo.processInfo.processIdentifier), \(KeyboardProbeLog.memory())")
        if mode == .unmutedWithActivity {
            Self.holdActivity(until: activityEnd)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    nonisolated private static func holdActivity(until end: DispatchSemaphore) {
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Dictation") { expired in
            log("activity \(expired ? "expired" : "granted")")
            if expired { end.signal() } else { end.wait() }
        }
    }

    func heard(peak: Float, capturedAt: TimeInterval) {
        buffers += 1
        if peak == 0 { silentBuffers += 1 }
        self.peak = max(self.peak, peak)
        if let lastCapturedAt { longestGap = max(longestGap, capturedAt - lastCapturedAt) }
        lastCapturedAt = capturedAt
    }

    private func tick() {
        let now = Date().timeIntervalSince1970
        let since = String(format: "%.1f", now - hiddenAt)
        let step = String(format: "%.1f", now - lastTick)
        Self.log("+\(since) s (step \(step)): \(buffers) buffers, \(silentBuffers) silent, peak \(String(format: "%.4f", peak)), longest gap \(String(format: "%.2f", longestGap)) s, window \(capture.isInWindow) \(KeyboardProbeLog.memory())")
        lastTick = now
        buffers = 0
        silentBuffers = 0
        peak = 0
        longestGap = 0
        capture.describePage { Self.log("+\(since) s page: \($0)") }
        if now - hiddenAt >= Self.limit { end("time limit").finishHiddenRecording() }
    }

    /// Ends the watch and moves on to the next mode; the recording itself goes on.
    @discardableResult
    func end(_ reason: String) -> KeyboardLocalDictation {
        let now = Date().timeIntervalSince1970
        Self.log("+\(String(format: "%.1f", now - hiddenAt)) s \(reason): \(buffers) buffers since the last line, \(String(format: "%.1f", now - lastTick)) s ago")
        timer?.invalidate()
        activityEnd.signal()
        Self.current = nil
        Self.runs += 1
        return dictation
    }

    nonisolated static func log(_ message: String) {
        let line = "\(Date().formatted(.iso8601.time(includingFractionalSeconds: true))) \(message)\n"
        queue.async {
            let url = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: KeyboardBridge.appGroup)!
                .appendingPathComponent("Library/Caches/hidden-recording-test.log")
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(line.utf8).write(to: url)
            }
        }
    }

    nonisolated private static let queue = DispatchQueue(label: "hidden-recording-test")
}
