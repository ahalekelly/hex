import XCTest
@testable import HEX

final class OpenAITranscriptionTests: XCTestCase {
    func testBodyHeadSendsFieldsBeforeTheFileAndSkipsUnsafeKeywords() {
        let head = String(decoding: OpenAITranscription.bodyHead(
            boundary: "B",
            language: "nl",
            keywords: ["Hex", "a<b", "line\nbreak", "cr\rhere", "x>y", "Adrian Kelly"]
        ), as: UTF8.self)

        XCTAssertEqual(head, """
        --B\r
        Content-Disposition: form-data; name="model"\r
        \r
        gpt-transcribe\r
        --B\r
        Content-Disposition: form-data; name="languages[]"\r
        \r
        nl\r
        --B\r
        Content-Disposition: form-data; name="keywords[]"\r
        \r
        Hex\r
        --B\r
        Content-Disposition: form-data; name="keywords[]"\r
        \r
        Adrian Kelly\r
        --B\r
        Content-Disposition: form-data; name="file"; filename="dictation.wav"\r
        Content-Type: audio/wav\r
        \r

        """)
        XCTAssertEqual(String(decoding: OpenAITranscription.bodyTail(boundary: "B"), as: UTF8.self), "\r\n--B--\r\n")
    }

    func testBodyHeadOmitsLanguageForAutomatic() {
        let head = String(decoding: OpenAITranscription.bodyHead(boundary: "B", language: nil, keywords: []), as: UTF8.self)
        XCTAssertFalse(head.contains("languages[]"))
        XCTAssertFalse(head.contains("keywords[]"))
    }

    func testStatusMapping() {
        XCTAssertNil(OpenAITranscription.failure(forStatus: 200))
        XCTAssertEqual(OpenAITranscription.failure(forStatus: 429), .rateLimited)
        for status in [401, 402, 403] {
            XCTAssertEqual(OpenAITranscription.failure(forStatus: status), .rejectedKey)
        }
        XCTAssertEqual(OpenAITranscription.failure(forStatus: 500), .unavailable(status: 500))
        XCTAssertEqual(OpenAITranscription.failure(forStatus: 404), .unavailable(status: 404))
    }

    func testChosenLanguageOnlyWhenPickedAndListed() {
        let defaults = UserDefaults(suiteName: "OpenAITranscriptionTests")!
        defaults.removePersistentDomain(forName: "OpenAITranscriptionTests")
        let settings = LanguageSettings(defaults: defaults)
        XCTAssertNil(OpenAITranscription.chosenLanguage(settings))
        settings.dictationLanguage = "de-DE"
        XCTAssertEqual(OpenAITranscription.chosenLanguage(settings), "de")
        settings.dictationLanguage = "zh-Hans-CN"
        XCTAssertEqual(OpenAITranscription.chosenLanguage(settings), "zh")
        settings.dictationLanguage = "nb-NO"
        XCTAssertNil(OpenAITranscription.chosenLanguage(settings))
    }
}
