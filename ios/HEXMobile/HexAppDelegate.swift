import SwiftUI
import UIKit
import UserNotifications

@MainActor
final class HexAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate, ObservableObject {
    /// Set by a tap on `KeyboardRemoval`'s notification, until the setup sheet opens.
    @Published var opensSetup = false
    private var installing = UIBackgroundTaskIdentifier.invalid
    /// Every wake's completion handler, called once the install it waits for ends: iOS may
    /// wake Hex again before an install ends.
    private var eventsHandled: [() -> Void] = []

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    /// `KeyboardRemoval`'s is the only notification Hex posts.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            Task { @MainActor in opensSetup = true }
        }
        completionHandler()
    }

    /// iOS launches or wakes Hex in the background when a request the keyboard started finishes
    /// while the keyboard isn't running, or when its own does (`HexOwnWake`). For either daily
    /// wake, Hex stays up a few seconds so MetricKit can hand over crash reports and they
    /// upload. For the typing model download (`TypingLMBackgroundDownload`), Hex installs it in
    /// the time iOS gives (about 30 seconds, not promised); an install cut short starts over
    /// from the stored zip when Hex next opens.
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        let log = TypingLMModelStore.log
        log.notice("app: woken for \(identifier, privacy: .public)")
        guard identifier != HexWake.identifier, identifier != HexOwnWake.identifier else {
            Task {
                if identifier == HexWake.identifier {
                    await withCheckedContinuation { delivered in HexWake.finishInApp { delivered.resume() } }
                }
                await HexOwnWake.shared.requestNext()
                KeyboardRemoval.check()
                Task { await KeyboardCheckIn.sendIfDue() }
                try? await Task.sleep(for: .seconds(10))
                completionHandler()
            }
            return
        }
        let clock = ContinuousClock()
        let started = clock.now
        let elapsed: @Sendable () -> Double = { (clock.now - started) / .milliseconds(1) / 1000 }
        eventsHandled.append(completionHandler)
        if installing == .invalid {
            installing = application.beginBackgroundTask(withName: "typing-model-install") {
                log.notice("app: background time ran out after \(elapsed(), format: .fixed(precision: 1)) s")
                TypingLMDownload.shared.stopTask()
                self.finish()
            }
        }
        TypingLMBackgroundDownload.finishInApp {
            Task { @MainActor in
                await TypingLMDownload.shared.installKeyboardDownload()
                let installed = TypingLMDownload.shared.isInstalled
                log.notice("app: done after \(elapsed(), format: .fixed(precision: 1)) s, model installed: \(installed)")
                self.finish()
            }
        }
    }

    private func finish() {
        let handlers = eventsHandled
        eventsHandled = []
        handlers.forEach { $0() }
        guard installing != .invalid else { return }
        UIApplication.shared.endBackgroundTask(installing)
        installing = .invalid
    }
}
