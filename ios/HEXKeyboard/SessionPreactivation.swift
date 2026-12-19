import AVFAudio
import CallKit

/// An experiment: does the microphone open sooner when Hex already holds an active audio session
/// like WebKit's, so iOS has the speaker-and-microphone route built before the tap? Every other
/// appearance of the keyboard holds one ("on"), recording nothing. Each start's
/// `CaptureTimeline` line says which kind it was in; compare `getUserMedia` minus `devices`.
@MainActor
final class SessionPreactivation {
    static let shared = SessionPreactivation()
    nonisolated static let held = Held()
    nonisolated private static let queue = KeyboardWarmDucking.audioSessionQueue
    private static let lastArmKey = "sessionPreactivationOn"

    private var owner: Int?
    /// This appearance's arm; nil until `begin`.
    private(set) var isOn: Bool?

    private init() {
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
                let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard type != AVAudioSession.InterruptionType.ended.rawValue else { return }
                Self.queue.async { Self.held.lost() }
            }
        }
        // iOS may suspend the keyboard with its host, without hiding it first.
        NotificationCenter.default.addObserver(forName: .NSExtensionHostWillResignActive, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.release() }
        }
    }

    /// Picks the appearance's arm, kept across launches so the two alternate.
    func begin(owner: Int, microphone: MicrophoneChoice, isBusy: Bool) {
        guard self.owner != owner else { return }
        release()
        self.owner = owner
        let on = !UserDefaults.standard.bool(forKey: Self.lastArmKey)
        UserDefaults.standard.set(on, forKey: Self.lastArmKey)
        isOn = on
        if !on {
            KeyboardProbeLog.shared.writeStart("own session off")
        } else if !isBusy {
            activate(owner: owner, microphone: microphone)
        }
    }

    func activate(owner: Int, microphone: MicrophoneChoice) {
        guard self.owner == owner, isOn == true else { return }
        Self.queue.async { Self.held.activate(microphone: microphone) }
    }

    func end(owner: Int) {
        guard self.owner == owner else { return }
        release()
        self.owner = nil
        isOn = nil
    }

    /// Waits, so the keyboard is never suspended holding the session.
    private func release() {
        guard isOn == true else { return }
        Self.queue.sync { Self.held.deactivate() }
    }

    /// The session itself. Every call is on `KeyboardWarmDucking.audioSessionQueue`.
    nonisolated final class Held: @unchecked Sendable {
        private let session = AVAudioSession.sharedInstance()
        private let calls = CXCallObserver()
        private var activeSince: TimeInterval?
        private var lastTry = "not tried"

        /// Another user of the shared session (`KeyboardWarmDucking`, `InterruptedAudio`) changes
        /// its category.
        private var isActive: Bool {
            activeSince != nil && session.category == .playAndRecord && session.mode == .videoChat
        }

        func activate(microphone: MicrophoneChoice) {
            guard !isActive else { return }
            activeSince = nil
            lastTry = attempt(microphone: microphone)
            KeyboardProbeLog.shared.writeStart("own session on, \(lastTry)")
        }

        private func attempt(microphone: MicrophoneChoice) -> String {
            if calls.calls.contains(where: { !$0.hasEnded }) { return "skipped: call" }
            var started = Date().timeIntervalSince1970
            func took() -> String { "setActive \(Int(((Date().timeIntervalSince1970 - started) * 1000).rounded())) ms" }
            do {
                // WebKit's category, mode and options, but mixable. The mode allows Bluetooth
                // hands-free by itself, which would put headphones in call audio while typing.
                try session.setCategory(
                    .playAndRecord, mode: .videoChat,
                    options: [.mixWithOthers, .allowBluetoothA2DP, .allowAirPlay, .defaultToSpeaker]
                )
                try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
                let inputs = session.microphones
                guard !microphone.allowsBluetooth, inputs.allSatisfy({ $0.port == .builtInMic }) else {
                    return "skipped: another microphone"
                }
                try? session.prefer(inputs.first)
                let otherAudio = session.isOtherAudioPlaying ? ", other audio playing" : ""
                started = Date().timeIntervalSince1970
                try session.setActive(true, options: [])
                activeSince = Date().timeIntervalSince1970
                return took() + otherAudio
            } catch {
                return "\(took()) error \((error as NSError).code)"
            }
        }

        func lost() { activeSince = nil }

        func deactivate() {
            guard activeSince != nil else { return }
            activeSince = nil
            do {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                KeyboardProbeLog.shared.writeStart("own session deactivation error \((error as NSError).code)")
            }
        }

        /// The chosen microphone, read without touching the session's route; nil when the
        /// session isn't held or the choice needs its own category.
        func microphone(for choice: MicrophoneChoice) -> Microphone? {
            guard isActive, !choice.allowsBluetooth else { return nil }
            return MicrophoneRoute.capture(choice, from: session.microphones)
        }

        /// For the timeline of a start whose touch-down was at `pressedAt`.
        func state(isOn: Bool?, pressedAt: TimeInterval) -> String {
            guard let isOn else { return "undecided" }
            guard isOn else { return "off" }
            let active = isActive ? activeSince.map { $0 <= pressedAt ? "active" : "active too late" } : nil
            return "on, \(active ?? "not active"), \(lastTry)"
        }
    }
}
