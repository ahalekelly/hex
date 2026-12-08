import AVFAudio
import Foundation
import Security

/// Transcribes a recording with OpenAI's `gpt-transcribe`, the only engine this fork dictates
/// with (`CloudDictation`), from the app and the keyboard alike.
nonisolated enum OpenAITranscription {
    enum Failure: HexDescribedError, NoSpeechError, Equatable {
        case missingKey
        case keychain(OSStatus)
        case rejectedKey
        case rateLimited
        case offline
        case unavailable(status: Int?)
        case tooLong
        case empty

        var errorDescription: String? {
            switch self {
            case .missingKey:
                String(localized: "Add your OpenAI API key in Hex › Settings › Dictation.")
            case .keychain(let status):
                String(localized: "Hex couldn't use the keychain for your OpenAI API key (error \(status)). Enter it again in Hex › Settings › Dictation.")
            case .rejectedKey:
                String(localized: "OpenAI rejected your API key. Check it in Hex › Settings › Dictation.")
            case .rateLimited:
                String(localized: "OpenAI is rate limiting your API key. Try again in a moment.")
            case .offline:
                String(localized: "Hex couldn't reach OpenAI. Check your connection and try again.")
            case .unavailable(let status?):
                String(localized: "OpenAI couldn't transcribe that (HTTP \(status)). Try again.")
            case .unavailable(nil):
                String(localized: "OpenAI couldn't transcribe that. Try again.")
            case .tooLong:
                String(localized: "That recording is too long for OpenAI. Try a shorter one.")
            case .empty:
                String(localized: "No speech heard.")
            }
        }

        var meansNoSpeech: Bool { self == .empty }
    }

    /// Whether the same recording may go through later: the connection, OpenAI's limits or
    /// OpenAI itself, not the key, the recording's length or silence.
    static func isWorthRetrying(_ error: Error) -> Bool {
        switch error as? Failure {
        case .offline, .rateLimited, .unavailable: true
        case .missingKey, .keychain, .rejectedKey, .tooLong, .empty, nil: false
        }
    }

    static let endpoint = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
    static let model = "gpt-transcribe"
    /// The language codes `gpt-transcribe` takes in `languages[]`; Chinese takes a regional
    /// code instead (`zh-cn`, `zh-tw`, `zh-hk`).
    static let languages: Set<String> = [
        "ar", "bg", "ca", "cs", "da", "de", "el", "en", "es", "fa", "fi", "fr", "hi", "hr", "hu", "id",
        "it", "ja", "ko", "mk", "ms", "nl", "pl", "pt", "ro", "ru", "sk", "sv", "th", "tr", "uk", "ur",
        "vi", "yue",
    ]
    /// What the upload is resampled to: 16-bit mono at 16 kHz fits 13 minutes in OpenAI's
    /// 25 MB limit, where the keyboard's 48 kHz captures fit 4.
    static let sampleRate: Double = 16_000

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // Under the keyboard's transcription watchdog (`KeyboardJobWatchdog.transcription`, 120 s),
        // which would end the dictation without a message.
        configuration.timeoutIntervalForResource = 90
        return URLSession(configuration: configuration)
    }()

    /// The language picked in Settings › Dictation language, when OpenAI takes it; nil lets
    /// OpenAI detect the language (Automatic, or one it doesn't list).
    static func chosenLanguage(_ settings: LanguageSettings = LanguageSettings()) -> String? {
        guard let picked = settings.dictationLanguage else { return nil }
        let language = Locale.Language(identifier: picked)
        guard let code = language.languageCode?.identifier else { return nil }
        guard code == "zh" else { return languages.contains(code) ? code : nil }
        switch language.region?.identifier {
        case "TW": return "zh-tw"
        case "HK", "MO": return "zh-hk"
        case nil where language.script == .hanTraditional: return "zh-tw"
        default: return "zh-cn"
        }
    }

    /// `hints` go to `keywords[]`: custom vocabulary and Learn how I type's meant words.
    static func transcribe(_ audio: URL, hints: [String], language: String?) async throws -> String {
        guard let key = try OpenAIKey.read() else { throw Failure.missingKey }
        let boundary = "hex-\(UUID().uuidString)"
        // Streamed from a file, so a long recording never sits in the keyboard's memory twice.
        let speech = temporaryFile("wav")
        let body = temporaryFile("multipart")
        defer {
            try? FileManager.default.removeItem(at: speech)
            try? FileManager.default.removeItem(at: body)
        }
        try resample(audio, to: speech)
        try writeBody(to: body, audio: speech, boundary: boundary, language: language, keywords: hints)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.upload(for: request, fromFile: body)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw error.code == .timedOut ? Failure.unavailable(status: nil) : Failure.offline
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if let failure = failure(forStatus: status) { throw failure }
        guard let text = try? JSONDecoder().decode(Response.self, from: data).text else {
            throw Failure.unavailable(status: status)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.empty }
        return trimmed
    }

    static func failure(forStatus status: Int) -> Failure? {
        switch status {
        case 200..<300: nil
        case 413: .tooLong
        case 429: .rateLimited
        case 401, 402, 403: .rejectedKey
        default: .unavailable(status: status)
        }
    }

    private struct Response: Decodable {
        let text: String
    }

    /// Every field before the audio, ending with the file part's headers: OpenAI reads the
    /// fields that come before the file.
    static func bodyHead(boundary: String, language: String?, keywords: [String]) -> Data {
        var text = ""
        func field(_ name: String, _ value: String) {
            text += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
        }
        field("model", model)
        if let language { field("languages[]", language) }
        let forbidden = CharacterSet(charactersIn: "<>\r\n")
        for term in keywords where term.rangeOfCharacter(from: forbidden) == nil {
            field("keywords[]", term)
        }
        text += "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"dictation.wav\"\r\nContent-Type: audio/wav\r\n\r\n"
        return Data(text.utf8)
    }

    static func bodyTail(boundary: String) -> Data {
        Data("\r\n--\(boundary)--\r\n".utf8)
    }

    private static func temporaryFile(_ pathExtension: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("openai-\(UUID().uuidString).\(pathExtension)")
    }

    /// Writes `audio` as a 16-bit mono WAV at `sampleRate`, a chunk at a time.
    static func resample(_ audio: URL, to output: URL) throws {
        let input = try AVAudioFile(forReading: audio)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: input.processingFormat, to: format),
              let chunk = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 16_384),
              let converted = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(16_384 * sampleRate / input.processingFormat.sampleRate) + 1_024
              ) else { throw CocoaError(.featureUnsupported) }
        let file = try AVAudioFile(forWriting: output, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        defer { file.close() }
        while true {
            var readError: Error?
            var conversionError: NSError?
            let status = converter.convert(to: converted, error: &conversionError) { _, inputStatus in
                guard input.framePosition < input.length else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try input.read(into: chunk)
                    inputStatus.pointee = .haveData
                    return chunk
                } catch {
                    readError = error
                    inputStatus.pointee = .endOfStream
                    return nil
                }
            }
            if let readError { throw readError }
            if status == .error { throw conversionError ?? CocoaError(.featureUnsupported) }
            if converted.frameLength > 0 { try file.write(from: converted) }
            if status == .endOfStream { return }
        }
    }

    private static func writeBody(to body: URL, audio: URL, boundary: String, language: String?, keywords: [String]) throws {
        guard FileManager.default.createFile(atPath: body.path, contents: bodyHead(boundary: boundary, language: language, keywords: keywords)) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let writer = try FileHandle(forWritingTo: body)
        defer { try? writer.close() }
        try writer.seekToEnd()
        let reader = try FileHandle(forReadingFrom: audio)
        defer { try? reader.close() }
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            try writer.write(contentsOf: chunk)
        }
        try writer.write(contentsOf: bodyTail(boundary: boundary))
    }
}

/// The OpenAI API key, in the App Group's keychain access group so the keyboard reads what the
/// app saved. The App Group entitlement both targets carry makes it an access group too.
nonisolated enum OpenAIKey {
    private static var item: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "api.openai.com",
            kSecAttrAccount as String: "api-key",
            kSecAttrAccessGroup as String: KeyboardBridge.appGroup,
        ]
    }

    static func read() throws -> String? {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw OpenAITranscription.Failure.keychain(status)
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func save(_ key: String) throws {
        let value: [String: Any] = [
            kSecValueData as String: Data(key.utf8),
            // The keyboard may dictate while the iPhone is locked (a Lock Screen reply).
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item.merging(value) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw OpenAITranscription.Failure.keychain(status) }
    }

    static func remove() throws {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw OpenAITranscription.Failure.keychain(status)
        }
    }
}
