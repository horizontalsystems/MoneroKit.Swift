@testable import MoneroKit
import XCTest

final class RedactedAddressTests: XCTestCase {
    func testKeepsSchemeHostAndPort() {
        XCTAssertEqual(redactedAddress("https://node.example.com:18089/json_rpc?token=secret"), "https://node.example.com:18089")
        XCTAssertEqual(redactedAddress("http://user:password@node.example.com:18089"), "http://node.example.com:18089")
        XCTAssertEqual(redactedAddress("node.example.com:18089"), "node.example.com:18089")
        XCTAssertEqual(redactedAddress("http://[2001:db8::1]:18089"), "http://[2001:db8::1]:18089")
        XCTAssertEqual(redactedAddress("https://node.example.com"), "https://node.example.com")
    }

    func testCredentialsTheParserMissesAreNotShown() {
        XCTAssertEqual(redactedAddress("http://user:123/secret@host"), "(unreadable address)")
        XCTAssertEqual(redactedAddress("http://user:12#x@host"), "(unreadable address)")
        XCTAssertEqual(redactedAddress("user:12#x@host"), "(unreadable address)")
    }

    func testUnreadableAddress() {
        XCTAssertEqual(redactedAddress(""), "(unreadable address)")
        XCTAssertEqual(redactedAddress("http://"), "(unreadable address)")
    }
}
