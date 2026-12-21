import HdWalletKit
import XCTest
@testable import ZanoKit

/// The words are not checked against the BIP39 lists or checksum (wallets imported from a backup
/// file are not validated by the app); only a blank seed is refused.
final class Bip39SeedValidationTests: XCTestCase {
    private let valid = ["abandon", "abandon", "abandon", "abandon", "abandon", "abandon", "abandon", "abandon", "abandon", "abandon", "abandon", "about"]

    private func assertRejected(_ words: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try secretDerivationFromBip39(mnemonic: words), file: file, line: line) { error in
            XCTAssertEqual(error as? ZanoKitError, .invalidSeed, file: file, line: line)
        }
    }

    /// The golden values were derived by this function on master (217193a), before the seed checks.
    func testValidSeedDerives() throws {
        let plain = try secretDerivationFromBip39(mnemonic: valid)
        XCTAssertEqual(plain, "bfafd1eb0e43da200c5c11537d355e458e7c326b3bc1b19f4546573d6bac9d0f")
        XCTAssertEqual(try secretDerivationFromBip39(mnemonic: valid, passphrase: "passphrase"), "28cfb6b639ff4358f3ce8d5c64c8fb8545502b5d4450af3af9c32b57cf223f08")
        XCTAssertNotEqual(try secretDerivationFromBip39(mnemonic: valid, passphrase: "passphrase"), plain)
    }

    func testBadChecksumDerives() throws {
        let words = Array(repeating: "abandon", count: 12)
        XCTAssertEqual(try secretDerivationFromBip39(mnemonic: words), "6e55ac957b6e1fc019ef07e86f3afedc7a0a6eec091f479120b7b1eedb8eb50c")
        XCTAssertNotEqual(try secretDerivationFromBip39(mnemonic: words), try secretDerivationFromBip39(mnemonic: valid))
    }

    /// As before this check: any non-blank list derives a wallet.
    func testSingleWordDerives() {
        XCTAssertNoThrow(try secretDerivationFromBip39(mnemonic: ["a"]))
    }

    func testBlankSeedsAreRejected() {
        assertRejected([])
        assertRejected([""])
        assertRejected([" ", "\n", "\t"])
        assertRejected(["\u{200B}"])
        assertRejected(["\u{FEFF}", "\u{200C}\u{200D}", " \u{2060} "])
        // Hangul fillers, variation selectors, a grapheme joiner, Mongolian selectors, Braille
        // blank, control characters.
        assertRejected(["\u{3164}", "\u{115F}\u{1160}", "\u{FFA0}"])
        assertRejected(["\u{FE0F}", "\u{E0100}", "\u{034F}", "\u{180B}\u{180C}\u{180D}"])
        assertRejected(["\u{2800}", "\u{0001}\u{007F}", "\u{0085}"])
    }

    func testEveryBip39WordIsNotBlank() {
        for language in Mnemonic.Language.allCases {
            for word in Mnemonic.wordList(for: language) {
                XCTAssertFalse(isBlankSeed([String(word)]), "\(language) \(word)")
            }
        }
    }

    func testBlankSeedsAreCleared() {
        XCTAssertTrue(isBlankSeed(["\u{200B}", " "]))
        XCTAssertFalse(isBlankSeed(["\u{200B}a"]))
        XCTAssertFalse(isBlankSeed(["\u{3164}7"]))
        XCTAssertFalse(isBlankSeed(valid))
    }
}
