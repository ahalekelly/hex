import XCTest
@testable import HEX

final class HexOwnWakeTests: XCTestCase {
    func testKeepsOneRequestPendingAndReplacesAFinishedOne() async throws {
        let wasEnabled = KeyboardMemoryReports().isEnabled
        defer { KeyboardMemoryReports().isEnabled = wasEnabled }
        KeyboardMemoryReports().isEnabled = true

        await HexOwnWake.shared.requestNext()
        await HexOwnWake.shared.requestNext()
        let first = try await onlyPending()
        XCTAssertEqual(try XCTUnwrap(first.earliestBeginDate).timeIntervalSinceNow, 20 * 3600, accuracy: 60)

        first.cancel()
        try await waitUntil { await self.pending().contains { $0.taskIdentifier != first.taskIdentifier } }
        let second = try await onlyPending()

        KeyboardMemoryReports().isEnabled = false
        second.cancel()
        try await waitUntil { await self.pending().isEmpty }
        try await Task.sleep(for: .seconds(1))
        let left = await pending()
        XCTAssertTrue(left.isEmpty, "asked again with sharing off")
    }

    private func pending() async -> [URLSessionTask] {
        await HexOwnWake.session.allTasks.filter { $0.state == .running }
    }

    private func onlyPending() async throws -> URLSessionTask {
        let tasks = await pending()
        XCTAssertEqual(tasks.count, 1)
        return try XCTUnwrap(tasks.first)
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("timed out")
    }
}
