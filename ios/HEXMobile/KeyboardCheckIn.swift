import Foundation

/// Tells Hex Cloud's developer, about once a day while sharing is on, that Hex still runs and
/// when its keyboard was last on screen, so a keyboard gone silent shows. The time is the
/// keyboard's own record in the App Group; which keyboards are enabled is never sent
/// (`KeyboardRemoval`).
@MainActor
enum KeyboardCheckIn {
    private static let sentAtKey = "diagnostics.keyboardCheckIn.sentAt"
    /// Under a day, so a day's wake that comes early still sends.
    private static let interval: TimeInterval = 20 * 3600

    private struct Report: Encodable {
        let install = KeyboardMemoryReports().install
        let model = KeyboardMemoryReports.machine
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let keyboardShownAt: Double
    }

    /// Nothing to send until the keyboard has run with Full Access, without which it can't
    /// write to the App Group.
    static func sendIfDue() async {
        let defaults = UserDefaults.standard
        guard KeyboardMemoryReports().isEnabled,
              Date().timeIntervalSince1970 - defaults.double(forKey: sentAtKey) >= interval,
              let shown = KeyboardBridge().fullAccessOnReport else { return }
        do {
            let body = try JSONEncoder().encode(Report(keyboardShownAt: shown.at))
            let (_, response) = try await URLSession.shared.data(for: KeyboardMemoryReports.uploadRequest(body))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            TypingLMModelStore.log.notice("app: sent the check-in, HTTP \(status, privacy: .public)")
            if status == 204 { defaults.set(Date().timeIntervalSince1970, forKey: sentAtKey) }
        } catch {
            TypingLMModelStore.log.error("app: could not send the check-in: \(error, privacy: .public)")
        }
    }
}
