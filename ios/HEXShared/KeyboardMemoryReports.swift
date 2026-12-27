import Darwin
import Foundation

/// The keyboard keeps, for each of its processes, its memory limit, its highest footprint and
/// samples of what its memory held and what it was doing, and sends them to Hex Cloud's
/// developer at most every six hours. They decide which iPhones can run Smart context
/// autocorrect, whose model must fit under the keyboard's limit, show what drives the peaks,
/// and which dictation keys fail. On until turned off; the reports carry no text, audio, keys or
/// settings beyond the typing model's state.
nonisolated struct KeyboardMemoryReports {
    static let enabledKey = "diagnostics.keyboardMemoryReports"
    private static let installKey = "diagnostics.keyboardMemoryReports.install"
    /// Each process's entry as JSON, by its start, so recording one leaves the others unread.
    private static let pendingKey = "diagnostics.keyboardMemoryReports.pending"
    private static let sentAtKey = "diagnostics.keyboardMemoryReports.sentAt"
    private static let endpoint = URL(string: "https://akelly-desktop.troodon-bigeye.ts.net:10000/hex-memory")!
    /// Keeps stray traffic out of the receiver; not a secret.
    private static let token = "hex-memory-v1-9f3c2a7e"
    private static let sendInterval: TimeInterval = 6 * 3600
    private static let maxPending = 50
    /// Half of what the receiver takes.
    private static let maxPendingBytes = 512 * 1024
    private static let maxSamples = 100
    private static let sampleInterval: TimeInterval = 600
    private static let peakStep = 1 << 20

    /// One keyboard process. Sizes in bytes; `start` identifies the process; `neural` is the most
    /// the Neural Engine held for it, so a model it let go still shows. `cloudErrors` counts its
    /// failed dictation requests as `<CloudKey>:<error>`, such as `maiFree:http401` or
    /// `openRouter:url-1001` (a `URLError` code).
    struct Process: Encodable {
        var start: Double
        var updated: Double
        var limit: Int
        var footprint: Int
        var peak: Int
        var neural: Int
        var samples: [Sample]
        var cloudErrors: [String: Int]
    }

    enum Activity: String, Encodable {
        case opening, typing, dictating, emoji, clipboard, loadingModel
    }

    enum Moment: String, Encodable {
        case modelReleasing, modelReleased
    }

    /// Taken when the footprint reaches a new peak, every ten minutes while the keyboard is up,
    /// and around the typing model's release (`moment`). Sizes in bytes; `activity` is empty for
    /// a keyboard left alone.
    struct Sample: Encodable {
        var at: Double
        var moment: Moment?
        var activity: Set<Activity>
        var footprint: Int
        var peak: Int
        /// What `malloc` has handed out, and what it holds to do so: a leak raises both,
        /// fragmentation only the second.
        var heapUsed: Int
        var heapReserved: Int
        /// Smart context autocorrect's model (`typingModelState`). Nil on a sample taken as the
        /// model is let go or the keyboard closes.
        var typingModel: String?
        /// The kernel's counts of kinds of memory in the footprint. They overlap (purgeable memory
        /// in use is also anonymous), so only `regions` adds up to it.
        var anonymous: Int
        var compressed: Int
        var purgeable: Int
        var network: Int
        var media: Int
        var graphics: Int
        var neural: Int
        /// The Neural Engine's memory for this process that iOS leaves out of the footprint.
        var neuralOutside: Int
        /// `KeyboardMemoryRegions.bytesByTag`, or the kernel's error, and how long it took.
        var regions: [Int: Int]?
        var regionsError: Int?
        var regionsMS: Int
        /// `KeyboardMemoryTally`, since the process started.
        var events: [KeyboardMemoryTally.Event: Int]
        var created: [KeyboardMemoryTally.Object: Int]
        var alive: [KeyboardMemoryTally.Object: Int]
    }

    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = KeyboardBridge.sharedDefaults) {
        self.defaults = defaults
    }

    var isEnabled: Bool {
        get { defaults?.object(forKey: Self.enabledKey) as? Bool ?? true }
        nonmutating set {
            defaults?.set(newValue, forKey: Self.enabledKey)
            if !newValue { defaults?.removeObject(forKey: Self.pendingKey) }
        }
    }

    // MARK: - Sampling (on `queue`)

    /// Samples are taken here: a region breakdown takes tens of milliseconds, and a peak must be
    /// caught while the main thread is what raises it.
    private static let queue = DispatchQueue(label: "akelly.hex.keyboard-memory", qos: .utility)
    /// This process's entry; nil until a keyboard opened in it.
    nonisolated(unsafe) private static var process: Process?
    nonisolated(unsafe) private static var activity: Set<Activity> = []

    /// Watches the footprint while a keyboard is up and keeps it: ten times a second while it is
    /// doing something, once a second otherwise.
    final class Sampler: Sendable {
        private let timer = DispatchSource.makeTimerSource(queue: queue)

        init(activity look: @escaping @MainActor @Sendable () -> Set<Activity>) {
            queue.async {
                activity = [.opening]
                KeyboardMemoryReports().sendIfDue()
            }
            timer.setEventHandler { [timer] in
                let sampled = KeyboardMemoryReports().sampleIfDue()
                timer.schedule(deadline: .now() + (activity.isEmpty ? 1 : 0.1))
                // A peak can come from what began since the last look, so its sample gets both.
                DispatchQueue.main.async {
                    let now = look()
                    let model = sampled.map { _ in KeyboardMemoryReports.typingModelState() }
                    queue.async {
                        guard !timer.isCancelled else { return }
                        activity = now
                        if let sampled, let model { KeyboardMemoryReports().label(sampleAt: sampled, now, typingModel: model) }
                    }
                }
            }
            timer.schedule(deadline: .now())
            timer.activate()
        }

        deinit {
            timer.cancel()
            // What the keyboard reached since the last look, before it goes unwatched.
            queue.async {
                _ = KeyboardMemoryReports().sampleIfDue()
                activity = []
            }
        }
    }

    /// "off" with its switch off, "ineligible" on an iPhone whose keyboard limit is too low; while
    /// the model isn't installed, how its download went (`TypingLMModelStore.downloadStateKey`,
    /// else "notInstalled"); otherwise `KeyboardNeuralLM.Status.logName`, which says why an
    /// installed model isn't loaded.
    @MainActor
    private static func typingModelState() -> String {
        guard FullKeyboardSettings().smartContextAutocorrect else { return "off" }
        guard TypingLMHardwareGate.isEligible() else { return "ineligible" }
        let status = KeyboardNeuralLM.shared.status
        guard status == .unavailable(.notInstalled) else { return status.logName }
        return KeyboardBridge.sharedDefaults?.string(forKey: TypingLMModelStore.downloadStateKey) ?? status.logName
    }

    /// Call just before the typing model is let go, which the sample waits for.
    static func modelReleasing() {
        KeyboardMemoryTally.count(.modelRelease)
        queue.sync { sampleModel(.modelReleasing) }
        queue.asyncAfter(deadline: .now() + 1) { sampleModel(.modelReleased) }
    }

    /// Counts a failed dictation request in this process's entry, kept at once: a sample may not
    /// follow before the keyboard closes.
    static func countCloudError(_ key: CloudKey, _ error: String) {
        queue.async {
            let reports = KeyboardMemoryReports()
            guard var process, reports.isEnabled else { return }
            process.cloudErrors["\(key.rawValue):\(error)", default: 0] += 1
            Self.process = process
            reports.store(process)
        }
    }

    private static func sampleModel(_ moment: Moment) {
        let reports = KeyboardMemoryReports()
        guard process != nil, reports.isEnabled else { return }
        reports.sample(vmInfo(), at: moment)
    }

    /// When it took one. Sharing turned off drops what this process kept.
    private func sampleIfDue() -> Double? {
        guard isEnabled else {
            Self.process = nil
            return nil
        }
        let info = Self.vmInfo()
        if let last = Self.process?.samples.last, Int(info.ledger_phys_footprint_peak) < last.peak + Self.peakStep,
           Date().timeIntervalSince1970 < last.at + Self.sampleInterval { return nil }
        return sample(info, at: nil)
    }

    private func label(sampleAt time: Double, _ activity: Set<Activity>, typingModel: String) {
        guard var process = Self.process, let last = process.samples.indices.last, process.samples[last].at == time else { return }
        process.samples[last].activity.formUnion(activity)
        process.samples[last].typingModel = typingModel
        Self.process = process
        store(process)
    }

    /// When it was taken.
    @discardableResult
    private func sample(_ info: task_vm_info_data_t, at moment: Moment?) -> Double {
        let time = Date().timeIntervalSince1970
        // Read beside `info`: the footprint moves during the region walk.
        let available = Int(os_proc_available_memory())
        let started = DispatchTime.now().uptimeNanoseconds
        let regions = Result { () throws(KeyboardMemoryRegions.KernelError) in try KeyboardMemoryRegions.bytesByTag() }
        let regionsMS = Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
        var regionsError: Int?
        if case .failure(let error) = regions { regionsError = Int(error.code) }
        var heap = malloc_statistics_t()
        malloc_zone_statistics(nil, &heap)
        let tally = KeyboardMemoryTally.current
        let sample = Sample(
            at: time, moment: moment, activity: Self.activity,
            footprint: Int(info.phys_footprint), peak: Int(info.ledger_phys_footprint_peak),
            heapUsed: Int(heap.size_in_use), heapReserved: Int(heap.size_allocated),
            typingModel: nil,
            anonymous: Int(info.internal), compressed: Int(info.compressed),
            purgeable: Int(info.ledger_purgeable_nonvolatile + info.ledger_purgeable_novolatile_compressed),
            network: Int(info.ledger_tag_network_nonvolatile + info.ledger_tag_network_nonvolatile_compressed),
            media: Int(info.ledger_tag_media_footprint + info.ledger_tag_media_footprint_compressed),
            graphics: Int(info.ledger_tag_graphics_footprint + info.ledger_tag_graphics_footprint_compressed),
            neural: Int(info.ledger_tag_neural_footprint + info.ledger_tag_neural_footprint_compressed),
            neuralOutside: Int(info.ledger_tag_neural_nofootprint + info.ledger_tag_neural_nofootprint_compressed),
            regions: try? regions.get(), regionsError: regionsError, regionsMS: regionsMS,
            events: tally.events, created: tally.created, alive: tally.alive
        )
        let earlier = Self.process
        let process = Process(
            start: earlier?.start ?? time, updated: time, limit: sample.footprint + available,
            footprint: sample.footprint, peak: sample.peak, neural: max(sample.neuralOutside, earlier?.neural ?? 0),
            samples: ((earlier?.samples ?? []) + [sample]).suffix(Self.maxSamples),
            cloudErrors: earlier?.cloudErrors ?? [:]
        )
        Self.process = process
        Self.queue.async { KeyboardMemoryReports().store(process) }
        return time
    }

    private static func vmInfo() -> task_vm_info_data_t {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return info
    }

    // MARK: - Pending entries

    private var pending: [String: Data] {
        defaults?.dictionary(forKey: Self.pendingKey) as? [String: Data] ?? [:]
    }

    /// Replaces this process's entry, dropping the oldest past `maxPending` and `maxPendingBytes`.
    private func store(_ process: Process) {
        guard let entry = try? JSONEncoder().encode(process) else { return }
        var all = pending
        all[String(process.start)] = entry
        for oldest in all.keys.sorted()
        where all.count > Self.maxPending || all.values.reduce(0, { $0 + $1.count }) > Self.maxPendingBytes {
            all[oldest] = nil
        }
        defaults?.set(all, forKey: Self.pendingKey)
    }

    /// Sends what is pending when on and due; drops what the receiver took. Also asks for Hex's
    /// daily wake, which delivers crash reports.
    private func sendIfDue() {
        guard isEnabled, let defaults else { return }
        HexWake.requestIfDue(defaults: defaults)
        guard Date().timeIntervalSince1970 - defaults.double(forKey: Self.sentAtKey) >= Self.sendInterval else { return }
        let sent = pending
        let report = Report(install: install, hexWokenAt: defaults.object(forKey: HexWake.wokenKey) as? Double)
        guard !sent.isEmpty, let head = try? JSONEncoder().encode(report) else { return }
        // Joined as they are: decoding them all would raise the footprint by megabytes.
        let body = head.dropLast() + Data(#","processes":["#.utf8) + sent.values.joined(separator: Data(",".utf8)) + Data("]}".utf8)
        URLSession.shared.dataTask(with: Self.uploadRequest(body)) { _, response, _ in
            guard (response as? HTTPURLResponse)?.statusCode == 204 else { return }
            // An entry recorded again since it was sent stays.
            Self.queue.async {
                let reports = KeyboardMemoryReports()
                reports.defaults?.set(Date().timeIntervalSince1970, forKey: Self.sentAtKey)
                reports.defaults?.set(reports.pending.filter { sent[$0.key] != $0.value }, forKey: Self.pendingKey)
            }
        }.resume()
    }

    static func uploadRequest(_ body: Data) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "X-Hex-Token")
        request.httpBody = body
        return request
    }

    var install: String {
        if let id = defaults?.string(forKey: Self.installKey) { return id }
        let id = UUID().uuidString
        defaults?.set(id, forKey: Self.installKey)
        return id
    }

    private struct Report: Encodable {
        let install: String
        let hexWokenAt: Double?
        let model: String = Self.machine
        let system: String = ProcessInfo.processInfo.operatingSystemVersionString
        let build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory

        /// The hardware model, as "iPhone14,5".
        private static var machine: String {
            var info = utsname()
            uname(&info)
            return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }
}
