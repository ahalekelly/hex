import Foundation
import Security

/// The cloud service this fork transcribes with, picked in Settings › Dictation.
nonisolated enum CloudProvider: String, CaseIterable, Sendable {
    case openRouter
    case mai

    var name: String {
        switch self {
        case .mai: "MAI-Transcribe"
        case .openRouter: "OpenRouter"
        }
    }
}

extension Notification.Name {
    /// The provider or one of its keys changed, so whether Hex has a key may have.
    static let cloudTranscriptionChanged = Notification.Name("hex.cloudTranscriptionChanged")
}

/// The provider and OpenRouter model, in the App Group so the keyboard reads what Hex saved.
nonisolated struct CloudTranscriptionSettings {
    static let defaultOpenRouterModel = "qwen/qwen3-asr-1.7b"
    private static let providerKey = "cloud.provider"
    private static let modelKey = "cloud.openRouterModel"
    private static let censorsSwearsKey = "cloud.censorsSwears"
    private let defaults = KeyboardBridge.sharedDefaults

    var provider: CloudProvider {
        get { defaults?.string(forKey: Self.providerKey).flatMap(CloudProvider.init(rawValue:)) ?? .openRouter }
        nonmutating set {
            defaults?.set(newValue.rawValue, forKey: Self.providerKey)
            NotificationCenter.default.post(name: .cloudTranscriptionChanged, object: nil)
        }
    }

    var openRouterModel: String {
        get { defaults?.string(forKey: Self.modelKey) ?? Self.defaultOpenRouterModel }
        nonmutating set { defaults?.set(newValue, forKey: Self.modelKey) }
    }

    /// Whether MAI-Transcribe writes swears as asterisks. OpenRouter has no such option.
    var censorsSwears: Bool {
        get { defaults?.bool(forKey: Self.censorsSwearsKey) ?? false }
        nonmutating set { defaults?.set(newValue, forKey: Self.censorsSwearsKey) }
    }

    /// The picked provider's keys in the order they are tried: MAI's free key, then its paid key.
    func keys() throws(CloudTranscriptionFailure) -> [(slot: CloudKey, key: String)] {
        let slots: [CloudKey] = provider == .mai ? [.maiFree, .maiPaid] : [.openRouter]
        var keys: [(slot: CloudKey, key: String)] = []
        for slot in slots {
            if let key = try slot.read() { keys.append((slot, key)) }
        }
        return keys
    }
}

/// One API key in the App Group's keychain access group, so the keyboard reads what Hex saved.
/// The App Group entitlement both targets carry makes it an access group too.
nonisolated enum CloudKey: String, CaseIterable, Sendable {
    /// Azure Speech's free (F0) tier: monthly minutes, tried first.
    case maiFree
    /// Azure Speech's paid (S0) tier.
    case maiPaid
    case openRouter

    var provider: CloudProvider { self == .openRouter ? .openRouter : .mai }

    private var item: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "hex.cloud-transcription",
            kSecAttrAccount as String: rawValue,
            kSecAttrAccessGroup as String: KeyboardBridge.appGroup,
        ]
    }

    func read() throws(CloudTranscriptionFailure) -> String? {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw CloudTranscriptionFailure.keychain(status) }
        return String(decoding: data, as: UTF8.self)
    }

    /// Saves in place, so a failed save keeps the old key. A new key starts with its quota unspent.
    func save(_ key: String) throws {
        let value: [String: Any] = [
            kSecValueData as String: Data(key.utf8),
            // The keyboard may dictate while the iPhone is locked (a Lock Screen reply).
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item.merging(value) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CloudTranscriptionFailure.keychain(status) }
        MAIQuota().forget(self)
        NotificationCenter.default.post(name: .cloudTranscriptionChanged, object: nil)
    }

    func remove() throws {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CloudTranscriptionFailure.keychain(status) }
        MAIQuota().forget(self)
        NotificationCenter.default.post(name: .cloudTranscriptionChanged, object: nil)
    }
}

/// When each MAI key's quota refills, after Azure answered 403. In the App Group, as each
/// keyboard process lives only seconds.
nonisolated struct MAIQuota {
    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = KeyboardBridge.sharedDefaults) {
        self.defaults = defaults
    }

    private func key(_ slot: CloudKey) -> String { "cloud.mai.spentUntil.\(slot.rawValue)" }

    /// When `slot`'s quota refills, while it is still spent at `now`.
    func spentUntil(_ slot: CloudKey, now: Date = Date()) -> Date? {
        guard let at = defaults?.object(forKey: key(slot)) as? Double, at > now.timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: at)
    }

    func markSpent(_ slot: CloudKey, until: Date) {
        defaults?.set(until.timeIntervalSince1970, forKey: key(slot))
    }

    func forget(_ slot: CloudKey) {
        defaults?.removeObject(forKey: key(slot))
    }

    /// When a spent Azure key refills: `Retry-After` seconds from now, else the next 2nd of the
    /// month at midnight UTC, a day past the month's start in every time zone, so an early try
    /// can't find the quota still spent and skip a month.
    static func refill(retryAfter: String?, now: Date) -> Date {
        if let retryAfter, let seconds = Double(retryAfter) { return now.addingTimeInterval(seconds) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var month = calendar.dateComponents([.year, .month], from: now)
        month.day = 2
        let thisMonth = calendar.date(from: month)!
        return thisMonth > now ? thisMonth : calendar.date(byAdding: .month, value: 1, to: thisMonth)!
    }
}
