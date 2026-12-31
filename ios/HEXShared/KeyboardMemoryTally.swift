import Foundation
import os

/// What this keyboard process has done and which of its heavy objects it holds, to tell memory
/// that grows with each appearance or dictation from memory that grows with time, and to show an
/// object that should have gone.
nonisolated enum KeyboardMemoryTally {
    enum Event: String, Encodable, CodingKeyRepresentable {
        /// `dictation` is a capture started, kept or not; iOS gives each living controller a
        /// `memoryWarning`.
        case appearance, dictation, modelLoad, modelRelease, prediction, memoryWarning
    }

    enum Object: String, Encodable, CodingKeyRepresentable {
        case controller, capture, fullKeyboard, emojiPanel, clipboardPanel
    }

    struct Counts {
        var events: [Event: Int] = [:]
        var created: [Object: Int] = [:]
        var alive: [Object: Int] = [:]
    }

    private static let counts = OSAllocatedUnfairLock(initialState: Counts())

    static var current: Counts { counts.withLock { $0 } }

    static func count(_ event: Event) {
        counts.withLock { $0.events[event, default: 0] += 1 }
    }

    /// Kept by an object for as long as it lives.
    final class Alive: Sendable {
        private let object: Object

        init(_ object: Object) {
            self.object = object
            counts.withLock {
                $0.created[object, default: 0] += 1
                $0.alive[object, default: 0] += 1
            }
        }

        deinit {
            let object = object
            counts.withLock { $0.alive[object, default: 0] -= 1 }
        }
    }
}
