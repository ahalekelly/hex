import Foundation

/// The keyboard keeps, for each of its processes,
/// the highest memory footprint iOS measured, its memory limit and the Neural Engine's memory,
/// and sends them to Hex Cloud's developer at most every six hours. They decide which iPhones
/// can run Smart context autocorrect, whose model must fit under the keyboard's limit. On until
/// turned off; the reports carry no text, audio or settings.
nonisolated struct KeyboardMemoryReports {
    static let enabledKey = "diagnostics.keyboardMemoryReports"
    private static let installKey = "diagnostics.keyboardMemoryReports.install"
    private static let pendingKey = "diagnostics.keyboardMemoryReports.pending"
    private static let sentAtKey = "diagnostics.keyboardMemoryReports.sentAt"
    private static let endpoint = URL(string: "https://akelly-desktop.troodon-bigeye.ts.net:10000/hex-memory")!
    /// Keeps stray traffic out of the receiver; not a secret.
    private static let token = "hex-memory-v1-9f3c2a7e"
    private static let sendInterval: TimeInterval = 6 * 3600
    private static let maxPending = 500

    /// One keyboard process. Sizes in bytes; `start` identifies the process; `neural` is the most
    /// the Neural Engine held for it, so a model it let go still shows.
    struct Process: Codable, Equatable {
        var start: Double
        var updated: Double
        var limit: Int
        var footprint: Int
        var peak: Int
        var neural: Int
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

    var pending: [Process] {
        guard let data = defaults?.data(forKey: Self.pendingKey) else { return [] }
        return (try? JSONDecoder().decode([Process].self, from: data)) ?? []
    }

    /// When this process first recorded, which identifies its entry.
    private static let processStart = Date().timeIntervalSince1970
    /// Main thread only.
    nonisolated(unsafe) private static var lastRecorded: Process?

    /// Records this keyboard process's memory when on, unless its peak and Neural Engine memory
    /// are what it last recorded.
    func recordProcess(now: Date = Date()) {
        guard isEnabled else { return }
        let memory = KeyboardNeuralLM.Memory.current()
        let process = Process(
            start: Self.processStart, updated: now.timeIntervalSince1970, limit: memory.footprint + memory.available,
            footprint: memory.footprint, peak: memory.peak, neural: max(memory.neural, Self.lastRecorded?.neural ?? 0)
        )
        if let last = Self.lastRecorded, last.peak == process.peak, last.neural == process.neural { return }
        Self.lastRecorded = process
        record(process)
    }

    /// Replaces this process's entry with `process`, keeping the newest `maxPending`.
    func record(_ process: Process) {
        var all = pending.filter { $0.start != process.start }
        all.append(process)
        store(Array(all.suffix(Self.maxPending)))
    }

    /// Sends what is pending when on and due; drops what the receiver took.
    func sendIfDue(now: Date = Date()) {
        guard isEnabled, let defaults else { return }
        let processes = pending
        guard !processes.isEmpty,
              now.timeIntervalSince1970 - defaults.double(forKey: Self.sentAtKey) >= Self.sendInterval else { return }
        guard let body = try? JSONEncoder().encode(Report(install: install, processes: processes)) else { return }
        let request = Self.uploadRequest(body)
        URLSession.shared.dataTask(with: request) { _, response, _ in
            guard (response as? HTTPURLResponse)?.statusCode == 204 else { return }
            // On main, as `record` is. An entry recorded again since it was sent stays.
            DispatchQueue.main.async {
                let reports = KeyboardMemoryReports()
                reports.defaults?.set(now.timeIntervalSince1970, forKey: Self.sentAtKey)
                reports.store(reports.pending.filter { !processes.contains($0) })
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

    private func store(_ processes: [Process]) {
        defaults?.set(try? JSONEncoder().encode(processes), forKey: Self.pendingKey)
    }

    private struct Report: Encodable {
        let install: String
        let model: String = Self.machine
        let system: String = ProcessInfo.processInfo.operatingSystemVersionString
        let build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
        let processes: [Process]

        /// The hardware model, as "iPhone14,5".
        private static var machine: String {
            var info = utsname()
            uname(&info)
            return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }
}
