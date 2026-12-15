import Foundation
import MetricKit
import XCTest
@testable import HEX

@available(iOS 27, *)
final class DiagnosticReportsTests: XCTestCase {
    func testCrashKeepsTemplateAndDropsExceptionText() throws {
        let stack: [String: Any] = ["callStackThreads": [], "callStackPerThread": true, "binaryInfo": []]
        let rawException = [
            "composedMessage": "Invalid sample input", "formatString": "Invalid %@", "arguments": ["sample input"],
            "exceptionType": "objc", "className": "NSException", "exceptionName": "NSInvalidArgumentException",
        ] as [String: Any]
        let wire = try encode(["crashDiagnostic": ["callStackTree": stack, "exceptionReason": rawException]])
        XCTAssertTrue(wire.contains("Invalid %@"))
        XCTAssertTrue(wire.contains("NSInvalidArgumentException"))
        XCTAssertTrue(wire.contains("akelly.hex.mobile.keyboard"))
        XCTAssertFalse(wire.contains("sample input"))
        XCTAssertFalse(wire.contains("composedMessage"))
        XCTAssertFalse(wire.contains("arguments"))
    }

    func testKeyboardMemoryExceptionKeepsAppleReport() throws {
        let stack: [String: Any] = ["callStackThreads": [], "callStackPerThread": true, "binaryInfo": []]
        let wire = try encode(["memoryExceptionDiagnostic": ["callStackTree": stack]])
        XCTAssertTrue(wire.contains("memoryExceptionDiagnostic"))
        XCTAssertTrue(wire.contains("akelly.hex.mobile.keyboard"))
        XCTAssertTrue(wire.contains("callStackTree"))
    }

    private func encode(_ result: [String: Any]) throws -> String {
        let osVersion = ["platform": "iOS", "number": "27.2", "buildNumber": "24C52"]
        let environment: [String: Any] = [
            "regionFormat": "US", "osVersion": osVersion, "deviceType": "iPhone14,5", "platformArchitecture": "arm64",
            "lowPowerModeEnabled": false, "isTestFlightApp": true, "applicationVersion": "9.0.0",
            "applicationBuildVersion": "108", "bundleIdentifier": "akelly.hex.mobile.keyboard", "signpostData": [], "states": [],
        ]
        var payload = result
        payload["environment"] = environment
        payload["timeRange"] = ["begin": 0, "end": 1]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let diagnostic = try JSONDecoder().decode(DiagnosticReport.self, from: data)
        let report = try XCTUnwrap(DiagnosticReports.Report(diagnostic, install: UUID().uuidString))
        return String(decoding: try report.encoded(), as: UTF8.self)
    }
}
