import Darwin
@testable import HEX
import XCTest

final class KeyboardMemoryRegionsTests: XCTestCase {
    func testCountsTheWrittenPartOfARegionUnderItsTag() throws {
        let tag = 250 // VM_MEMORY_APPLICATION_SPECIFIC_11
        let size = 8 << 20
        let before = try KeyboardMemoryRegions.bytesByTag()[tag, default: 0]
        let region = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, Int32(tag) << 24, 0)
        XCTAssertNotEqual(region, MAP_FAILED)
        defer { munmap(region, size) }

        memset(region, 1, size / 2)

        XCTAssertEqual(try KeyboardMemoryRegions.bytesByTag()[tag, default: 0] - before, size / 2)
    }

    func testAddsUpToTheFootprint() throws {
        let total = try KeyboardMemoryRegions.bytesByTag().values.reduce(0, +)
        let footprint = KeyboardNeuralLM.Memory.current().footprint
        XCTAssertEqual(Double(total), Double(footprint), accuracy: Double(footprint) * 0.25)
    }
}
