import Foundation
import MetricKit
import OSLog

@available(iOS 27, *)
enum DiagnosticReports {
    private static let log = Logger(subsystem: "akelly.hex.mobile", category: "diagnostics")

    static let monitor = Task {
        let manager = MetricManager()
        let settings = KeyboardMemoryReports()
        for await diagnostic in manager.diagnosticReports {
            guard settings.isEnabled, let report = Report(diagnostic, install: settings.install) else { continue }
            do {
                let request = KeyboardMemoryReports.uploadRequest(try report.encoded())
                let (_, response) = try await URLSession.shared.data(for: request)
                if let response = response as? HTTPURLResponse, response.statusCode != 204 {
                    log.error("Diagnostic receiver returned HTTP \(response.statusCode, privacy: .public)")
                }
            } catch {
                log.error("Could not send the diagnostic report")
            }
        }
    }

    struct Report: Encodable {
        let install: String
        let diagnostic: DiagnosticReport

        init?(_ diagnostic: DiagnosticReport, install: String) {
            switch diagnostic.environment.bundleIdentifier {
            case "akelly.hex.mobile", "akelly.hex.mobile.keyboard", "akelly.hex.mobile.widgets":
                break
            default:
                return nil
            }
            switch diagnostic.result {
            case .crash, .memoryException, .cpuException:
                self.install = install
                self.diagnostic = diagnostic
            default:
                return nil
            }
        }

        func encoded() throws -> Data {
            let data = try JSONEncoder().encode(self)
            guard case .crash(let crash) = diagnostic.result, crash.exceptionReason != nil else { return data }
            // An SDK representation change must drop the report before exception text can leave the phone.
            guard var envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var payload = envelope["diagnostic"] as? [String: Any],
                  var crashJSON = payload["crashDiagnostic"] as? [String: Any],
                  var reason = crashJSON["exceptionReason"] as? [String: Any],
                  reason.removeValue(forKey: "arguments") != nil,
                  reason.removeValue(forKey: "composedMessage") != nil
            else {
                throw CocoaError(.coderInvalidValue)
            }
            crashJSON["exceptionReason"] = reason
            payload["crashDiagnostic"] = crashJSON
            envelope["diagnostic"] = payload
            return try JSONSerialization.data(withJSONObject: envelope)
        }
    }
}
