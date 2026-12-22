import Foundation
import Network

/// Whether the iPhone has a connection, for in-keyboard dictation: a warning while it records
/// offline, and a recording kept after an offline failure sent again once a connection returns.
/// Also whether it is one a model downloads on by itself (`KeyboardParakeetSettings.isUnmetered`).
@MainActor
final class KeyboardConnectivity {
    private let monitor = NWPathMonitor()
    /// nil until the monitor's first answer.
    private(set) var isOnline: Bool?
    private(set) var isUnmetered: Bool?
    var onChange: ((Bool) -> Void)?
    /// Once, at the monitor's first answer, which may come after the keyboard appeared.
    var onFirstAnswer: (() -> Void)?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let unmetered = KeyboardParakeetSettings.isUnmetered(
                satisfied: online, expensive: path.isExpensive, constrained: path.isConstrained,
                cellular: path.usesInterfaceType(.cellular)
            )
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.update(online, unmetered: unmetered)
                }
            }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    deinit {
        monitor.cancel()
    }

    private func update(_ online: Bool, unmetered: Bool) {
        let first = isUnmetered == nil
        isUnmetered = unmetered
        if first { onFirstAnswer?() }
        guard online != isOnline else { return }
        isOnline = online
        onChange?(online)
    }
}
