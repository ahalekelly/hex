import SwiftUI
import UserNotifications

/// iOS can drop Hex from the enabled keyboards while an update installs, and an app can't add
/// its keyboard back, so Hex tells the person: one notification per removal, and Home for as
/// long as it lasts. All of it stays on the iPhone: Apple lets an app read which keyboards
/// are enabled only if neither that nor anything derived from it is sent.
@MainActor
enum KeyboardRemoval {
    /// Whether Hex was enabled when last checked; absent until it has been.
    private static let enabledKey = "keyboard.enabled"
    private static let notification = "keyboard-removed"

    /// Whether Hex's keyboard was enabled and no longer is.
    @discardableResult
    static func check() -> Bool {
        guard let keyboards = UserDefaults.standard.stringArray(forKey: "AppleKeyboards") else { return false }
        let isEnabled = keyboards.contains(KeyboardSetupMonitor.keyboardBundleID)
        let last = UserDefaults.standard.object(forKey: enabledKey) as? Bool
        // A keyboard that has run with Full Access was enabled, though Hex never checked.
        guard isEnabled || last != nil || KeyboardBridge().fullAccessOnReport != nil else { return false }
        if isEnabled != last {
            UserDefaults.standard.set(isEnabled, forKey: enabledKey)
            if isEnabled {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notification])
            } else {
                notify()
            }
        }
        return !isEnabled
    }

    /// iOS shows it only with Hex in the background; in front, Home says it.
    private static func notify() {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Hex keyboard was removed")
        content.body = String(localized: "Tap here, then Keyboards, and turn on Hex Keyboard.")
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: notification, content: content, trigger: nil)) { error in
            TypingLMModelStore.log.notice("app: Hex was removed from the keyboards; notification error: \(String(describing: error), privacy: .public)")
        }
    }

    /// Opens Hex's own page in Settings, whose Keyboards row turns it back on. Apps can't link
    /// to the list of keyboards itself.
    static func addBack() {
        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
    }

    /// iOS asks only the first time.
    static func askToNotify() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    nonisolated static func canNotify() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .authorized
    }
}

/// On Home while Hex is missing from the enabled keyboards.
struct KeyboardRemovedBanner: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.body)
                    .foregroundStyle(HexTheme.danger)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Hex was removed from your keyboards")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(HexTheme.textBase)
                    Text("In Settings, tap Keyboards, then turn on Hex Keyboard.")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            Button(action: KeyboardRemoval.addBack) {
                Text("Open Settings")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(HexTheme.textBase)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Color.white.opacity(0.09), in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.leading, 31)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(HexTheme.dangerSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("keyboard-removed-banner")
    }
}
