import AVFAudio
import XCTest
@testable import HEX

final class OpenAITranscriptionTests: XCTestCase {
    func testChosenLanguageSendsOnlyListedCodesAndRegionalChinese() {
        let defaults = UserDefaults(suiteName: "OpenAITranscriptionTests")!
        defaults.removePersistentDomain(forName: "OpenAITranscriptionTests")
        let settings = LanguageSettings(defaults: defaults)
        XCTAssertNil(OpenAITranscription.chosenLanguage(settings))
        let expected: [String: String?] = [
            "de-DE": "de",
            "yue-CN": "yue",
            "nb-NO": nil,
            "zh-Hans-CN": "zh-cn",
            "zh-Hans": "zh-cn",
            "zh-Hant-TW": "zh-tw",
            "zh-Hant": "zh-tw",
            "zh-HK": "zh-hk",
            "zh-Hant-HK": "zh-hk",
        ]
        for (picked, code) in expected {
            settings.dictationLanguage = picked
            XCTAssertEqual(OpenAITranscription.chosenLanguage(settings), code, picked)
        }
    }

    func testResampleWrites16kHzMono16Bit() throws {
        let folder = FileManager.default.temporaryDirectory
        let source = folder.appendingPathComponent("resample-source-\(UUID().uuidString).wav")
        let output = folder.appendingPathComponent("resample-output-\(UUID().uuidString).wav")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: output)
        }
        // Three seconds of a 440 Hz tone at 48 kHz, as the keyboard's capture writes it.
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true))
        let frames: AVAudioFrameCount = 144_000
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.int16ChannelData)[0]
        for index in 0..<Int(frames) {
            samples[index] = Int16(sin(Double(index) * 2 * .pi * 440 / 48_000) * 10_000)
        }
        let file = try AVAudioFile(forWriting: source, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        try file.write(from: buffer)
        file.close()

        try OpenAITranscription.resample(source, to: output)

        let resampled = try AVAudioFile(forReading: output)
        XCTAssertEqual(resampled.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(resampled.fileFormat.channelCount, 1)
        XCTAssertEqual(resampled.fileFormat.settings[AVLinearPCMBitDepthKey] as? Int, 16)
        XCTAssertEqual(Double(resampled.length), 48_000, accuracy: 200)
    }
}
