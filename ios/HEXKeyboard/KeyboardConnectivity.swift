import Foundation
import Network

/// Whether the iPhone has a connection, for in-keyboard dictation: a warning while it records
/// offline, and a recording kept after an offline failure sent again once a connection returns.
@MainActor
final class KeyboardConnectivity {
    private let monitor = NWPathMonitor()
    /// nil until the monitor's first answer.
    private(set) var isOnline: Bool?
    var onChange: ((Bool) -> Void)?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.update(online) }
            }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    deinit {
        monitor.cancel()
    }

    private func update(_ online: Bool) {
        guard online != isOnline else { return }
        isOnline = online
        onChange?(online)
    }
}
