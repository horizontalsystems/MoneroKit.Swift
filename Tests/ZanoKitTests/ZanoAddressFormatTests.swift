import XCTest
@testable import ZanoKit

final class ZanoAddressFormatTests: XCTestCase {
    // Valid per ZANO_PlainWallet_getAddressInfo: the first two are derived by the library from
    // the derivation 0x01 * 32, the integrated ones carry the same keys and an 8-byte payment id
    // (the last v2 one none).
    private let regular = "ZxDQRGpN3jUQZAaStscacsgxE3UR1ERQd9QTX1StQHEqc2UT1nY1dJt1Vn2dsepAWaBqvoxMUMpZ7LYJaHkvQ7YE2eFzx4rho"
    private let auditable = "aZxbDWPt44jjkA3p86WniojJmWHqgnNu5Nn4tJVGg5tBavb8e6Q5S5N8XfnmQ8CmsCGw5PpuLENVZhZ8YgK4ujXc9f1kqoDYBAv"
    private let integrated = "iZ2tYZuv7nnQZAaStscacsgxE3UR1ERQd9QTX1StQHEqc2UT1nY1dJt1Vn2dsepAWaBqvoxMUMpZ7LYJaHkvQ7YEYznLCZinLa914W8eQV1W"
    private let auditableIntegrated = "aiZXJ5JR5tFjkA3p86WniojJmWHqgnNu5Nn4tJVGg5tBavb8e6Q5S5N8XfnmQ8CmsCGw5PpuLENVZhZ8YgK4ujXc9f1kqgznS9y1qjcTLw4V21"
    private let integratedV2 = "iZ562SPk2wgQZAaStscacsgxE3UR1ERQd9QTX1StQHEqc2UT1nY1dJt1Vn2dsepAWaBqvoxMUMpZ7LYJaHkvQ7YEYznKhZygh4Y1EFPMqimkq"
    private let auditableIntegratedV2 = "iZ562SPk2wgQZAaStscacsgxE3UR1ERQd9QTX1StQHEqc2UT1nY1dJt1Vn2dsepAWaBqvoxMUMpZ7LYJaHkvQ7YEYznLCT9mBbA1EFPQw2Tyf"
    private let integratedV2WithoutPaymentId = "iZ562SPk2wgQZAaStscacsgxE3UR1ERQd9QTX1StQHEqc2UT1nY1dJt1Vn2dsepAWaBqvoxMUMpZ7LYJaHkvQ7YE8FT8R4ZsSm"

    private var all: [String] {
        [regular, auditable, integrated, auditableIntegrated, integratedV2, auditableIntegratedV2, integratedV2WithoutPaymentId]
    }

    private func isValid(_ address: String) -> Bool {
        ZanoAddressFormat.isValid(address, networkType: .mainnet)
    }

    func testAcceptsEveryAddressKind() {
        for address in all {
            XCTAssertTrue(isValid(address), address)
        }
    }

    /// The checksum catches a typo: one character changed at the start, in the keys and at the end.
    func testRejectsEveryAddressWithOneCharacterChanged() {
        for address in all {
            for offset in [3, 40, address.count - 1] {
                var chars = Array(address)
                chars[offset] = chars[offset] == "2" ? "3" : "2"
                XCTAssertFalse(isValid(String(chars)), "\(address) changed at \(offset)")
            }
        }
    }

    /// The testnet prefixes could not be confirmed against the library.
    func testRejectsEveryAddressOffMainnet() {
        for address in all {
            XCTAssertFalse(ZanoAddressFormat.isValid(address, networkType: .testnet), address)
        }
    }

    func testRejectsMalformedAddresses() {
        let invalid = [
            "",
            "zano", // alias
            "@zano",
            regular.lowercased(),
            String(regular.dropLast()), // no valid block size
            String(regular.dropLast(2)), // a valid block size, too short
            String(regular.dropLast()) + "0", // not base58
            " " + regular,
            regular + "\n",
            // Monero prefix 18, same keys
            "496XUjn5fWscGNiV8rEUmsdkeU2ZBxngHBa1UppcFVbnJGL9pQBKZXfiNhpdGedeYwcXBVHqjcRP1c8Aofc9gt3g9X4NT3B",
            // Regular prefix with a payment id
            "ZxDQRGpN3jUQZAaStscacsgxE3UR1ERQd9QTX1StQHEqc2UT1nY1dJt1Vn2dsepAWaBqvoxMUMpZ7LYJaHkvQ7YEYznLCZinLa914WBUKypB",
            // Auditable prefix without the flags byte
            "aZxbDWPt44jjkA3p86WniojJmWHqgnNu5Nn4tJVGg5tBavb8e6Q5S5N8XfnmQ8CmsCGw5PpuLENVZhZ8YgK4ujXc2xjmT1JwYd",
            // A full block over 2^64
            String(repeating: "z", count: 11),
        ]

        for address in invalid {
            XCTAssertFalse(isValid(address), address)
        }
    }
}
