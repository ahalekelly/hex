import AVFAudio
import XCTest
@testable import HEX

final class CloudTranscriptionTests: XCTestCase {
    private var defaults: UserDefaults!
    private var quota: MAIQuota!
    private let now = Date(timeIntervalSince1970: 1_780_000_000)
    private let keys: [(slot: CloudKey, key: String)] = [(.maiFree, "free"), (.maiPaid, "paid")]

    override func setUp() {
        defaults = UserDefaults(suiteName: "CloudTranscriptionTests")
        defaults.removePersistentDomain(forName: "CloudTranscriptionTests")
        quota = MAIQuota(defaults: defaults)
    }

    func testRefillUsesRetryAfterSeconds() {
        XCTAssertEqual(MAIQuota.refill(retryAfter: "3600", now: now), now.addingTimeInterval(3600))
    }

    func testRefillIsTheNextSecondOfTheMonthInUTC() {
        XCTAssertEqual(MAIQuota.refill(retryAfter: nil, now: utc("2026-03-01T23:00:00Z")), utc("2026-03-02T00:00:00Z"))
        XCTAssertEqual(MAIQuota.refill(retryAfter: nil, now: utc("2026-03-02T00:00:00Z")), utc("2026-04-02T00:00:00Z"))
        XCTAssertEqual(MAIQuota.refill(retryAfter: nil, now: utc("2026-12-20T12:00:00Z")), utc("2027-01-02T00:00:00Z"))
    }

    func testSpentFreeKeyFallsBackToPaidAndIsRemembered() async throws {
        let (slot, _, _) = try await send(keys, answers: ["free": 403, "paid": 200])
        XCTAssertEqual(slot, .maiPaid)
        XCTAssertEqual(quota.spentUntil(.maiFree, now: now), MAIQuota.refill(retryAfter: nil, now: now))

        var tried: [String] = []
        _ = try await send(keys, answers: ["paid": 200]) { tried.append($0) }
        XCTAssertEqual(tried, ["paid"])
    }

    func testRateLimitedFreeKeyFallsBackWithoutMarkingIt() async throws {
        let (slot, _, _) = try await send(keys, answers: ["free": 429, "paid": 200])
        XCTAssertEqual(slot, .maiPaid)
        XCTAssertNil(quota.spentUntil(.maiFree, now: now))
    }

    func testBrokenFreeKeyFallsBackToPaid() async throws {
        let (slot, _, response) = try await send(keys, answers: ["free": 401, "paid": 200])
        XCTAssertEqual(slot, .maiPaid)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertNil(quota.spentUntil(.maiFree, now: now))
    }

    func testLastKeyAnswersEvenWhenSpent() async throws {
        let (slot, _, response) = try await send(keys, answers: ["free": 403, "paid": 403])
        XCTAssertEqual(slot, .maiPaid)
        XCTAssertEqual(response.statusCode, 403)
        XCTAssertNil(quota.spentUntil(.maiPaid, now: now), "a paid key's 403 is billing, not monthly minutes")

        let single = [keys[0]]
        let (_, _, again) = try await send(single, answers: ["free": 403])
        XCTAssertEqual(again.statusCode, 403)
    }

    func testModelRefusingVerboseJSONIsAskedAgainInPlainJSONAndRemembered() async throws {
        let plain = OpenRouterPlainModels(defaults: defaults)
        let refusal = #"{"error":{"message":"The selected model does not support response_format \"verbose_json\". Use \"json\" instead.","code":400}}"#
        var asked: [Bool] = []
        let send: (Bool) async throws -> (Data, HTTPURLResponse) = { verbose in
            asked.append(verbose)
            return verbose ? (Data(refusal.utf8), self.response(400)) : (Data(#"{"text":"hi"}"#.utf8), self.response(200))
        }
        let (_, first) = try await OpenRouterTranscription.sendNamingLanguage(model: "google/chirp-3", plain: plain, send: send)
        XCTAssertEqual(first.statusCode, 200)
        XCTAssertEqual(asked, [true, false])

        asked = []
        _ = try await OpenRouterTranscription.sendNamingLanguage(model: "google/chirp-3", plain: plain, send: send)
        XCTAssertEqual(asked, [false])
    }

    func testOtherBadRequestsSurfaceWithoutResending() async throws {
        let plain = OpenRouterPlainModels(defaults: defaults)
        var asked: [Bool] = []
        let (_, answer) = try await OpenRouterTranscription.sendNamingLanguage(model: "openai/whisper-large-v3", plain: plain) { verbose in
            asked.append(verbose)
            return (Data(#"{"error":{"message":"Invalid request parameters","code":400}}"#.utf8), self.response(400))
        }
        XCTAssertEqual(answer.statusCode, 400)
        XCTAssertEqual(asked, [true])
        XCTAssertFalse(plain.contains("openai/whisper-large-v3"))
    }

    func testOggOpusPagesAreValidAndEndAtTheRecordingsLength() throws {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("tone-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        let seconds = 3.0
        try writeTone(to: wav, sampleRate: 48_000, seconds: seconds)

        let pages = try oggPages(OggOpusEncoder.encode(wav))
        XCTAssertGreaterThan(pages.count, 3, "at least two audio pages")
        XCTAssertEqual(pages.first?.flags, 0x02)
        XCTAssertEqual(pages.last?.flags, 0x04)
        XCTAssertEqual(pages.map(\.sequence), Array(0..<UInt32(pages.count)))
        XCTAssertEqual(pages.map(\.granule), pages.map(\.granule).sorted())
        let head = pages[0].body
        XCTAssertEqual(head.prefix(8), Data("OpusHead".utf8))
        let preSkip = Int64(head[10]) | Int64(head[11]) << 8
        XCTAssertEqual(pages.last?.granule, preSkip + Int64(seconds * 48_000))
        // Before the last page, a granule is every sample its packets decode to, pre-skip included.
        var decoded: Int64 = 0
        for page in pages[2..<(pages.count - 1)] {
            decoded += page.packets.reduce(0) { $0 + opusSamples($1) }
            XCTAssertEqual(page.granule, decoded)
        }
    }

    func testKeyboardUploadIncludesTheResampledWAVsTail() throws {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("capture-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        let capture = try KeyboardPCMFile(url: wav, inputSampleRate: 48_000)
        for _ in 0..<12 {
            capture.append(Data(count: 4096 * MemoryLayout<Int16>.size))
        }
        let frames = try capture.finish()
        XCTAssertEqual(frames, 16_384)
        let upload = try XCTUnwrap(RecordingUploads.take(for: wav))
        let pages = try oggPages(upload)
        let head = try XCTUnwrap(pages.first?.body)
        let preSkip = Int64(head[10]) + Int64(head[11]) * 256
        XCTAssertEqual(pages.last?.granule, preSkip + frames * 3)
    }

    func testEncodingNoAudioThrows() throws {
        XCTAssertThrowsError(try OggOpusEncoder().finish()) { error in
            XCTAssertEqual(error as? OggOpusError, .noAudio)
        }
    }

    private func send(
        _ keys: [(slot: CloudKey, key: String)], answers: [String: Int], tried: (String) -> Void = { _ in }
    ) async throws -> (CloudKey, Data, HTTPURLResponse) {
        try await MAITranscription.sendTryingKeys(keys, quota: quota, now: now) { _, key in
            tried(key)
            return (Data(), self.response(try XCTUnwrap(answers[key], "unexpected key \(key)")))
        }
    }

    private func response(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private func utc(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    private func writeTone(to url: URL, sampleRate: Double, seconds: Double) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let frames = AVAudioFrameCount(sampleRate * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for index in 0..<Int(frames) {
            buffer.int16ChannelData![0][index] = Int16(8_000 * sin(Double(index) * 2 * .pi * 440 / sampleRate))
        }
        try file.write(from: buffer)
    }

    /// A packet's length at 48 kHz from its TOC byte (RFC 6716 §3.1).
    private func opusSamples(_ packet: Data) -> Int64 {
        let toc = packet[packet.startIndex]
        let config = Int(toc >> 3)
        let tenthsOfMS = config < 12 ? [100, 200, 400, 600][config % 4] : config < 16 ? [100, 200][config % 2] : [25, 50, 100, 200][config % 4]
        let frames = switch toc & 0x3 {
        case 0: 1
        case 1, 2: 2
        default: Int(packet[packet.startIndex + 1] & 0x3F)
        }
        return Int64(frames * tenthsOfMS * 48 / 10)
    }

    private func oggPages(_ data: Data) throws -> [(flags: UInt8, granule: Int64, sequence: UInt32, body: Data, packets: [Data])] {
        var pages: [(flags: UInt8, granule: Int64, sequence: UInt32, body: Data, packets: [Data])] = []
        var offset = data.startIndex
        while offset < data.endIndex {
            XCTAssertEqual(data[offset..<offset + 4], Data("OggS".utf8))
            let count = Int(data[offset + 26])
            let lacing = data[offset + 27..<offset + 27 + count]
            let end = offset + 27 + count + lacing.reduce(0) { $0 + Int($1) }
            var page = Data(data[offset..<end])
            let stored = page[22..<26]
            OggWriter.stampChecksum(&page)
            XCTAssertEqual(page[22..<26], stored, "bad checksum")
            let granule = page[6..<14].reversed().reduce(Int64(0)) { $0 << 8 | Int64($1) }
            let sequence = page[18..<22].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            var packets: [Data] = []
            var packet = Data()
            var position = 27 + count
            for value in page[27..<(27 + count)] {
                packet.append(page[position..<(position + Int(value))])
                position += Int(value)
                if value < 255 {
                    packets.append(packet)
                    packet = Data()
                }
            }
            pages.append((page[5], granule, sequence, Data(page[(27 + count)...]), packets))
            offset = end
        }
        return pages
    }
}
