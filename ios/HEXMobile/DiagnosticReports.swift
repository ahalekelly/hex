import Foundation
import MetricKit
import OSLog

@available(iOS 27, *)
enum DiagnosticReports {
    private static let log = Logger(subsystem: "akelly.hex.mobile", category: "diagnostics")
    /// Reports the receiver hasn't taken yet. iOS may clear Caches when space runs low.
    static let saved = URL.cachesDirectory.appending(path: "diagnostic-reports", directoryHint: .isDirectory)

    /// iOS keeps a crash only once the app has created a `MetricManager` on that phone, and
    /// hands each report over once, so each is saved until the receiver takes it. Started at
    /// launch, before anything waits: a late listener can miss reports.
    static let monitor = Task {
        let manager = MetricManager()
        let settings = KeyboardMemoryReports()
        // Listed before any new report is saved, so none is sent twice.
        let unsent = ((try? FileManager.default.contentsOfDirectory(at: saved, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
        Task { for file in unsent { await send(file) } }
        for await diagnostic in manager.diagnosticReports {
            guard settings.isEnabled, let report = Report(diagnostic, install: settings.install) else { continue }
            do {
                await send(try save(report.encoded()))
            } catch {
                log.error("Could not save the diagnostic report")
            }
        }
    }

    static func save(_ report: Data) throws -> URL {
        try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
        let file = saved.appending(path: "\(UUID().uuidString).json")
        try report.write(to: file, options: .atomic)
        return file
    }

    static func send(_ file: URL) async {
        guard KeyboardMemoryReports().isEnabled else {
            // Saved as sharing went off, after `deleteSaved`.
            try? FileManager.default.removeItem(at: file)
            return
        }
        do {
            let (_, response) = try await URLSession.shared.data(for: KeyboardMemoryReports.uploadRequest(Data(contentsOf: file)))
            let status = (response as? HTTPURLResponse)?.statusCode
            guard status == 204 else {
                log.error("Diagnostic receiver returned HTTP \(status ?? 0, privacy: .public)")
                return
            }
            try FileManager.default.removeItem(at: file)
        } catch {
            log.error("Could not send the diagnostic report")
        }
    }

    /// No folder means nothing was saved.
    static func deleteSaved() {
        try? FileManager.default.removeItem(at: saved)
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
