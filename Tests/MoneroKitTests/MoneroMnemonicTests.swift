@testable import MoneroKit
import XCTest

final class MoneroMnemonicTests: XCTestCase {
    func testChecksumOfEmptyList() {
        XCTAssertEqual(MoneroMnemonic.checksumWord(dataWords: []), "")
    }

    func testKnownChecksumWord() {
        XCTAssertEqual(MoneroMnemonic.checksumWord(dataWords: Array(repeating: "abbey", count: 24)), "abbey")

        // CRC32("abbabdabi") = 0x9D58920B, modulo 3 = 0
        XCTAssertEqual(MoneroMnemonic.checksumWord(dataWords: ["abbey", "abducts", "ability"]), "abbey")
    }
}
