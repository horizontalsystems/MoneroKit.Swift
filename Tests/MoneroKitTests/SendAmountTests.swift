@testable import MoneroKit
import XCTest

final class SendAmountTests: XCTestCase {
    func testNonPositiveValueThrows() {
        for value in [0, -1, Int.min] {
            XCTAssertThrowsError(try SendAmount.value(value).resolvedValue()) { error in
                guard case MoneroCoreError.transactionSendFailed = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
        }
    }

    func testPositiveValue() throws {
        XCTAssertEqual(try SendAmount.value(1).resolvedValue(), 1)
        XCTAssertEqual(try SendAmount.value(.max).resolvedValue(), UInt64(Int.max))
    }

    func testAll() throws {
        XCTAssertEqual(try SendAmount.all.resolvedValue(), 0)
    }
}
