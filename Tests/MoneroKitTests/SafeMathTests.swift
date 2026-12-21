@testable import MoneroKit
import XCTest

final class SafeMathTests: XCTestCase {
    private func assertProgress(current: UInt64, target: UInt64, start: UInt64, progress: Int, remaining: Int, line: UInt = #line) {
        let result = syncProgress(current: current, target: target, start: start)
        XCTAssertEqual(result.progress, progress, line: line)
        XCTAssertEqual(result.remaining, remaining, line: line)
    }

    func testProgress() {
        assertProgress(current: 150, target: 300, start: 100, progress: 25, remaining: 150)
        assertProgress(current: 0, target: 0, start: 0, progress: 100, remaining: 0)
        assertProgress(current: 100, target: 100, start: 100, progress: 100, remaining: 0)
        assertProgress(current: 400, target: 300, start: 100, progress: 100, remaining: 0)
        assertProgress(current: 50, target: 300, start: 100, progress: 0, remaining: 200)
        assertProgress(current: 50, target: 60, start: 100, progress: 100, remaining: 0)
    }

    func testProgressWithExtremeHeights() {
        assertProgress(current: 3_000_000, target: .max, start: 0, progress: 0, remaining: .max)
        assertProgress(current: .max, target: .max, start: 0, progress: 100, remaining: 0)
        assertProgress(current: .max - 1, target: .max, start: 0, progress: 99, remaining: 1)
        assertProgress(current: .max, target: 1, start: .max, progress: 100, remaining: 0)
    }

    func testSafeSum() {
        XCTAssertEqual(safeSum([]), 0)
        XCTAssertEqual(safeSum([1, 2, 3]), 6)
        XCTAssertEqual(safeSum([.max, 0]), .max)
        XCTAssertNil(safeSum([.max, 1]))
    }
}
