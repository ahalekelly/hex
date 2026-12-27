import Foundation

/// Why a cloud transcription failed, in words for the keyboard and the app.
nonisolated enum CloudTranscriptionFailure: HexDescribedError, NoSpeechError, Equatable {
    case missingKey(CloudProvider)
    case keychain(OSStatus)
    case rejectedKey(CloudProvider)
    /// Azure answered 403 on the last MAI key: a free key's monthly minutes, or a paid key's
    /// spending limit.
    case quotaSpent(CloudKey, until: Date)
    case outOfCredits
    case modelUnavailable(String)
    case rateLimited(CloudProvider)
    case offline(CloudProvider)
    case unavailable(CloudProvider, status: Int?)
    case tooLong(CloudProvider)
    case empty

    var errorDescription: String? {
        switch self {
        case .missingKey(let provider):
            String(localized: "Add your \(provider.name) key in Hex › Settings › Dictation.")
        case .keychain(let status):
            String(localized: "Hex couldn't use the keychain for your key (error \(status)). Enter it again in Hex › Settings › Dictation.")
        case .rejectedKey(let provider):
            String(localized: "\(provider.name) rejected your key. Check it in Hex › Settings › Dictation.")
        case .quotaSpent(.maiFree, let until):
            String(localized: "Your free MAI-Transcribe minutes are used up until \(until.formatted(date: .abbreviated, time: .omitted)). Add a paid key in Hex › Settings › Dictation.")
        case .quotaSpent:
            String(localized: "Azure refused your paid MAI-Transcribe key: check its quota and billing in Azure.")
        case .outOfCredits:
            String(localized: "Your OpenRouter credits ran out. Add credits at openrouter.ai.")
        case .modelUnavailable(let model):
            String(localized: "OpenRouter can't use \(model) right now. Pick another model in Hex › Settings › Dictation.")
        case .rateLimited(let provider):
            String(localized: "\(provider.name) is rate limiting your key. Try again in a moment.")
        case .offline(let provider):
            String(localized: "Hex couldn't reach \(provider.name). Check your connection.")
        case .unavailable(let provider, let status?):
            String(localized: "\(provider.name) couldn't transcribe that (HTTP \(status)). Try again.")
        case .unavailable(let provider, nil):
            String(localized: "\(provider.name) couldn't transcribe that. Try again.")
        case .tooLong(let provider):
            String(localized: "That recording is too long for \(provider.name). Try a shorter one.")
        case .empty:
            String(localized: "No speech heard.")
        }
    }

    var meansNoSpeech: Bool { self == .empty }

    var isOffline: Bool {
        if case .offline = self { return true }
        return false
    }

    /// Whether the same recording may go through later: the connection, a rate limit or an
    /// outage, not the key, a spent quota, the recording or silence.
    var isWorthRetrying: Bool {
        switch self {
        case .offline, .rateLimited, .unavailable: true
        case .missingKey, .keychain, .rejectedKey, .quotaSpent, .outOfCredits, .modelUnavailable, .tooLong, .empty: false
        }
    }
}

/// Transcribes a recording with the provider picked in Settings › Dictation (`CloudProvider`),
/// the only engine this fork dictates with (`CloudDictation`), from the app and the keyboard.
nonisolated enum CloudTranscription {
    static let session = URLSession(configuration: .ephemeral)
    /// The whole transcription's time (encoding, a second key or format), under the keyboard's
    /// watchdog (`KeyboardJobWatchdog.transcription`, 120 s), which would end the dictation
    /// without a message.
    static let deadline: Duration = .seconds(100)

    /// Why the picked provider can't transcribe: it has no key, or the keychain couldn't read
    /// one. Checked before recording starts.
    static func keyProblem() -> CloudTranscriptionFailure? {
        let settings = CloudTranscriptionSettings()
        do {
            return try settings.keys().isEmpty ? .missingKey(settings.provider) : nil
        } catch {
            return error
        }
    }

    /// Opens a connection to the picked provider while the user speaks, so the upload skips DNS,
    /// TCP and TLS (250–400 ms on Wi-Fi, measured in the simulator). A keyless HEAD: the provider
    /// refuses it, and `session` keeps the connection for the upload.
    static func connect() {
        let endpoint = switch CloudTranscriptionSettings().provider {
        case .mai: MAITranscription.endpoint
        case .openRouter: OpenRouterTranscription.endpoint
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "HEAD"
        session.dataTask(with: request).resume()
    }

    /// The transcript and the language the provider heard (ISO 639-1), when it says. `hints` are
    /// custom vocabulary and Learn how I type's meant words. `verbatim` keeps MAI from dropping
    /// fillers, for Hex's Verbatim style.
    static func transcribe(_ audio: URL, hints: [String], verbatim: Bool) async throws -> (text: String, heard: String?) {
        let provider = CloudTranscriptionSettings().provider
        return try await withThrowingTaskGroup(of: (text: String, heard: String?).self) { group in
            group.addTask { try await transcribeWithoutDeadline(audio, hints: hints, verbatim: verbatim) }
            group.addTask {
                try await Task.sleep(for: deadline)
                throw CloudTranscriptionFailure.unavailable(provider, status: nil)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private static func transcribeWithoutDeadline(_ audio: URL, hints: [String], verbatim: Bool) async throws -> (text: String, heard: String?) {
        let settings = CloudTranscriptionSettings()
        let provider = settings.provider
        let keys = try settings.keys()
        guard !keys.isEmpty else { throw CloudTranscriptionFailure.missingKey(provider) }
        let upload = temporaryFile("ogg")
        defer { try? FileManager.default.removeItem(at: upload) }
        try (RecordingUploads.take(for: audio) ?? OggOpusEncoder.encode(audio)).write(to: upload)
        let (text, heard) = switch provider {
        case .mai:
            try await MAITranscription.transcribe(
                upload, keys: keys, phrases: hints, verbatim: verbatim, censorsSwears: settings.censorsSwears
            )
        case .openRouter:
            try await OpenRouterTranscription.transcribe(
                upload, key: keys[0].key, model: settings.openRouterModel, language: OpenRouterTranscription.chosenLanguage()
            )
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CloudTranscriptionFailure.empty }
        return (trimmed, languageCode(heard))
    }

    /// The language Hex formats and translates a transcript in: one picked by hand stays; on
    /// Automatic, the language the provider heard, as the keyboard's variant of it when there
    /// is one; else `current`, the keyboard's.
    static func language(heard: String?, current: String, settings: LanguageSettings = LanguageSettings()) -> String {
        guard settings.dictationLanguage == nil, let heard else { return current }
        let variants = [current] + settings.keyboardLanguages.compactMap { settings.dictationLanguage(for: $0) }
        return variants.first { Locale.Language(identifier: $0).languageCode?.identifier == heard } ?? heard
    }

    /// Providers name the language heard as a code (`en`, `en-US`, `eng`), a name (`english`),
    /// or `auto` for none.
    static func languageCode(_ reported: String?) -> String? {
        guard let reported else { return nil }
        if let code = Locale.Language(identifier: reported).languageCode?.identifier(.alpha2) { return code }
        let english = Locale(identifier: "en")
        return Locale.LanguageCode.isoLanguageCodes.first {
            english.localizedString(forLanguageCode: $0.identifier)?.lowercased() == reported.lowercased()
        }?.identifier(.alpha2)
    }

    static func temporaryFile(_ pathExtension: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("cloud-\(UUID().uuidString).\(pathExtension)")
    }

    /// Uploads `body`, counting each failed attempt in the keyboard's diagnostics reports. No
    /// connection is `offline`, which the keyboard resends once back online; any other network
    /// failure (a timeout, TLS, a captive portal) is the provider's.
    static func send(_ request: URLRequest, body: URL, key: CloudKey) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.upload(for: request, fromFile: body)
            } catch URLError.networkConnectionLost {
                // A reused connection the provider closed while idle fails at once, and URLSession
                // never resends a POST; a fresh connection goes through.
                (data, response) = try await session.upload(for: request, fromFile: body)
            }
            guard let http = response as? HTTPURLResponse else { throw CloudTranscriptionFailure.unavailable(key.provider, status: nil) }
            if !(200..<300).contains(http.statusCode) { KeyboardMemoryReports.countCloudError(key, "http\(http.statusCode)") }
            return (data, http)
        } catch let error as URLError {
            switch error.code {
            case .cancelled: throw CancellationError()
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                throw CloudTranscriptionFailure.offline(key.provider)
            default:
                KeyboardMemoryReports.countCloudError(key, "url\(error.code.rawValue)")
                throw CloudTranscriptionFailure.unavailable(key.provider, status: nil)
            }
        }
    }

    /// Asks the provider whether it takes `key`, for free. MAI answers a form without audio 400
    /// for a key it takes and 401 for one it doesn't or from another region; 403 and 429 mean a
    /// real key that is spent or limited. OpenRouter's key endpoint answers 200 or 401.
    static func check(_ key: String, provider: CloudProvider) async throws {
        var request: URLRequest
        switch provider {
        case .mai:
            request = URLRequest(url: MAITranscription.endpoint)
            request.httpMethod = "POST"
            request.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
            request.setValue("multipart/form-data; boundary=hex", forHTTPHeaderField: "Content-Type")
            // An empty form; with no body at all, Azure answers 500.
            request.httpBody = Data("--hex--\r\n".utf8)
        case .openRouter:
            request = URLRequest(url: OpenRouterTranscription.keyURL)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let status = (try await session.data(for: request).1 as? HTTPURLResponse)?.statusCode
        switch (provider, status) {
        case (_, 401): throw CloudTranscriptionFailure.rejectedKey(provider)
        case (.mai, 400), (.mai, 403), (.mai, 429), (.openRouter, 200): return
        default: throw CloudTranscriptionFailure.unavailable(provider, status: status)
        }
    }

    /// Copies `file` into `handle` a megabyte at a time.
    static func append(_ file: URL, to handle: FileHandle) throws {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
        }
    }
}

/// Microsoft's MAI-Transcribe-2.5 through Azure Speech's fast transcription in West US 2, the
/// region that serves it. It detects the language itself and names it, so no locale is sent.
nonisolated enum MAITranscription {
    static let endpoint = URL(string: "https://westus2.api.cognitive.microsoft.com/speechtotext/transcriptions:transcribe?api-version=2025-10-15")!
    static let maxPhrases = 100

    static func transcribe(
        _ upload: URL, keys: [(slot: CloudKey, key: String)], phrases: [String], verbatim: Bool, censorsSwears: Bool
    ) async throws -> (String, String?) {
        let boundary = "hex-\(UUID().uuidString)"
        let body = CloudTranscription.temporaryFile("multipart")
        defer { try? FileManager.default.removeItem(at: body) }
        let definition = definition(phrases: phrases, verbatim: verbatim, censorsSwears: censorsSwears)
        try writeBody(to: body, upload: upload, boundary: boundary, definition: definition)
        let (slot, data, response) = try await sendTryingKeys(keys) { slot, key in
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            return try await CloudTranscription.send(request, body: body, key: slot)
        }
        switch response.statusCode {
        case 200..<300:
            guard let answer = try? JSONDecoder().decode(Response.self, from: data) else {
                throw CloudTranscriptionFailure.unavailable(.mai, status: response.statusCode)
            }
            return (answer.combinedPhrases.first?.text ?? "", answer.phrases?.first?.locale)
        case 401: throw CloudTranscriptionFailure.rejectedKey(.mai)
        case 403: throw CloudTranscriptionFailure.quotaSpent(slot, until: MAIQuota().spentUntil(slot) ?? Date())
        case 413: throw CloudTranscriptionFailure.tooLong(.mai)
        case 429: throw CloudTranscriptionFailure.rateLimited(.mai)
        default: throw CloudTranscriptionFailure.unavailable(.mai, status: response.statusCode)
        }
    }

    /// Sends with each key in turn, skipping one whose quota is spent unless it is the last.
    /// The free key's 403 (its monthly minutes) marks it spent until they refill; a 401, 403
    /// or 429 moves on to the next key, and the last key's answer is final.
    static func sendTryingKeys(
        _ keys: [(slot: CloudKey, key: String)],
        quota: MAIQuota = MAIQuota(),
        now: Date = Date(),
        send: (CloudKey, String) async throws -> (Data, HTTPURLResponse)
    ) async throws -> (CloudKey, Data, HTTPURLResponse) {
        let usable = keys.enumerated().filter { index, key in
            index == keys.count - 1 || quota.spentUntil(key.slot, now: now) == nil
        }.map(\.element)
        for (index, key) in usable.enumerated() {
            let (data, response) = try await send(key.slot, key.key)
            if response.statusCode == 403 && key.slot == .maiFree {
                quota.markSpent(key.slot, until: MAIQuota.refill(retryAfter: response.value(forHTTPHeaderField: "Retry-After"), now: now))
            }
            if index == usable.count - 1 || ![401, 403, 429].contains(response.statusCode) {
                return (key.slot, data, response)
            }
        }
        throw CloudTranscriptionFailure.missingKey(.mai)
    }

    private struct Response: Decodable {
        struct Combined: Decodable { let text: String }
        struct Phrase: Decodable { let locale: String? }
        let combinedPhrases: [Combined]
        let phrases: [Phrase]?
    }

    /// `clean` drops fillers and false starts, as dictation wants; Verbatim keeps them.
    static func definition(phrases: [String], verbatim: Bool, censorsSwears: Bool) -> String {
        var definition: [String: Any] = [
            "enhancedMode": [
                "enabled": true,
                "model": "MAI-Transcribe-2.5",
                "modelOptions": ["transcribeStyle": verbatim ? "verbatim" : "clean"],
            ],
            "profanityFilterMode": censorsSwears ? "Masked" : "None",
        ]
        let phrases = Array(phrases.prefix(maxPhrases))
        if !phrases.isEmpty { definition["phraseList"] = ["phrases": phrases] }
        let data = try! JSONSerialization.data(withJSONObject: definition, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private static func writeBody(to body: URL, upload: URL, boundary: String, definition: String) throws {
        let head = "--\(boundary)\r\nContent-Disposition: form-data; name=\"definition\"\r\n\r\n\(definition)\r\n"
            + "--\(boundary)\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"dictation.ogg\"\r\nContent-Type: audio/ogg\r\n\r\n"
        guard FileManager.default.createFile(atPath: body.path, contents: Data(head.utf8)) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: body)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try CloudTranscription.append(upload, to: handle)
        try handle.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }
}

/// OpenRouter's transcription endpoint, with the model picked in Settings › Dictation, through
/// providers that keep no data (`zdr`). It takes the audio as base64 JSON, up to 25 MB for most
/// models: over 100 minutes of Hex's Opus.
nonisolated enum OpenRouterTranscription {
    static let endpoint = URL(string: "https://openrouter.ai/api/v1/audio/transcriptions")!
    static let modelsURL = URL(string: "https://openrouter.ai/api/v1/models?output_modalities=transcription&zdr=true")!
    static let keyURL = URL(string: "https://openrouter.ai/api/v1/key")!
    /// The ISO 639-1 codes sent as `language`; any other language is left for the model to detect.
    static let languages: Set<String> = [
        "ar", "bg", "ca", "cs", "da", "de", "el", "en", "es", "fa", "fi", "fr", "hi", "hr", "hu", "id",
        "it", "ja", "ko", "mk", "ms", "nl", "pl", "pt", "ro", "ru", "sk", "sv", "th", "tr", "uk", "ur",
        "vi", "zh",
    ]

    struct Model: Decodable, Hashable, Identifiable {
        let id: String
        let name: String
    }

    /// The language picked in Settings › Dictation language, when it is one models take; nil
    /// on Automatic.
    static func chosenLanguage(_ settings: LanguageSettings = LanguageSettings()) -> String? {
        guard let picked = settings.dictationLanguage,
              let code = Locale(identifier: picked).language.languageCode?.identifier,
              languages.contains(code) else { return nil }
        return code
    }

    static func transcribe(_ upload: URL, key: String, model: String, language: String?) async throws -> (String, String?) {
        let body = CloudTranscription.temporaryFile("json")
        defer { try? FileManager.default.removeItem(at: body) }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await sendNamingLanguage(model: model) { verbose in
            try writeBody(to: body, upload: upload, model: model, language: language, verbose: verbose)
            return try await CloudTranscription.send(request, body: body, key: .openRouter)
        }
        switch response.statusCode {
        case 200..<300:
            guard let answer = try? JSONDecoder().decode(Response.self, from: data) else {
                throw CloudTranscriptionFailure.unavailable(.openRouter, status: response.statusCode)
            }
            return (answer.text, answer.language)
        case 401, 403: throw CloudTranscriptionFailure.rejectedKey(.openRouter)
        case 402: throw CloudTranscriptionFailure.outOfCredits
        case 404: throw CloudTranscriptionFailure.modelUnavailable(model)
        case 413: throw CloudTranscriptionFailure.tooLong(.openRouter)
        case 429: throw CloudTranscriptionFailure.rateLimited(.openRouter)
        default: throw CloudTranscriptionFailure.unavailable(.openRouter, status: response.statusCode)
        }
    }

    /// OpenRouter's transcription models that keep no data, by name.
    static func models() async throws -> [Model] {
        struct Catalog: Decodable { let data: [Model] }
        let (data, response) = try await URLSession.shared.data(from: modelsURL)
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 200 else { throw CloudTranscriptionFailure.unavailable(.openRouter, status: status) }
        return try JSONDecoder().decode(Catalog.self, from: data).data.sorted { $0.name < $1.name }
    }

    /// Asks for `verbose_json`, the only answer that names the language heard, unless the model
    /// is known to refuse it. A model's refusal (that 400 alone) is remembered and the request
    /// sent again as plain `json`, once.
    static func sendNamingLanguage(
        model: String,
        plain: OpenRouterPlainModels = OpenRouterPlainModels(),
        send: (_ verbose: Bool) async throws -> (Data, HTTPURLResponse)
    ) async throws -> (Data, HTTPURLResponse) {
        guard !plain.contains(model) else { return try await send(false) }
        let (data, response) = try await send(true)
        guard response.statusCode == 400, refusesVerbose(data) else { return (data, response) }
        plain.insert(model)
        return try await send(false)
    }

    private static func refusesVerbose(_ data: Data) -> Bool {
        struct Refusal: Decodable {
            struct Detail: Decodable { let message: String }
            let error: Detail
        }
        let message = try? JSONDecoder().decode(Refusal.self, from: data).error.message
        return message?.contains("does not support response_format \"verbose_json\"") == true
    }

    private struct Response: Decodable {
        let text: String
        let language: String?
    }

    /// The JSON body, the audio base64-encoded into it a chunk at a time so a long recording
    /// never sits in the keyboard's memory whole.
    private static func writeBody(to body: URL, upload: URL, model: String, language: String?, verbose: Bool) throws {
        let encode = { (value: String) in String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }
        var head = "{\"model\":\(try encode(model)),"
        if let language { head += "\"language\":\(try encode(language)),"  }
        if verbose { head += "\"response_format\":\"verbose_json\"," }
        head += "\"provider\":{\"zdr\":true},\"input_audio\":{\"format\":\"ogg\",\"data\":\""
        guard FileManager.default.createFile(atPath: body.path, contents: Data(head.utf8)) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: body)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let reader = try FileHandle(forReadingFrom: upload)
        defer { try? reader.close() }
        // A multiple of 3 bytes, so each chunk's base64 joins the next without padding.
        while let chunk = try reader.read(upToCount: 3 << 16), !chunk.isEmpty {
            try handle.write(contentsOf: chunk.base64EncodedData())
        }
        try handle.write(contentsOf: Data("\"}}".utf8))
    }
}

/// OpenRouter models that refused `verbose_json`, asked for plain `json` from then on. In the
/// App Group, so the keyboard and the app learn it once.
nonisolated struct OpenRouterPlainModels {
    private static let key = "cloud.openRouter.plainJSONModels"
    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = KeyboardBridge.sharedDefaults) {
        self.defaults = defaults
    }

    func contains(_ model: String) -> Bool {
        defaults?.stringArray(forKey: Self.key)?.contains(model) == true
    }

    func insert(_ model: String) {
        defaults?.set((defaults?.stringArray(forKey: Self.key) ?? []) + [model], forKey: Self.key)
    }
}
