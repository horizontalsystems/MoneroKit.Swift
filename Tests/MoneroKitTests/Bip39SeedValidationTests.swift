import HdWalletKit
@testable import MoneroKit
import XCTest

/// The words are not checked against the BIP39 lists or checksum (wallets imported from a backup
/// file are not validated by the app); only a blank seed is refused.
final class Bip39SeedValidationTests: XCTestCase {
    private let valid = ["abandon", "abandon", "abandon", "abandon", "abandon", "abandon", "abandon", "abandon", "abandon", "abandon", "abandon", "about"]

    private func assertRejected(_ words: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try legacySeedFromBip39(mnemonic: words), file: file, line: line) { error in
            XCTAssertEqual(error as? MoneroKitError, .invalidSeed, file: file, line: line)
        }
    }

    /// The golden values were derived by this function on master (217193a), before the seed checks.
    func testValidSeedDerives() throws {
        let plain = try legacySeedFromBip39(mnemonic: valid)
        XCTAssertEqual(plain, "subtly emerge cucumber wield jester neutral echo guide problems hiding necklace tapestry offend tell erase ugly envy turnip click iguana pebbles idols listen nail cucumber")
        XCTAssertEqual(try legacySeedFromBip39(mnemonic: valid, passphrase: "passphrase"), "rapid ceiling toaster owls ruffled awful whole feline pegs dunes jellyfish welders duke jewels splendid fleet rafts value umpire annoyed hotel issued scrub smog rafts")
        XCTAssertNotEqual(try legacySeedFromBip39(mnemonic: valid, passphrase: "passphrase"), plain)
    }

    func testBadChecksumDerives() throws {
        let words = Array(repeating: "abandon", count: 12)
        XCTAssertEqual(try legacySeedFromBip39(mnemonic: words), "lazy equip tender gecko lava dyslexic unjustly fidget dilute reef arbitrary uttered punch zesty usual sack owed different lexicon cowl begun soil jive linen owed")
        XCTAssertNotEqual(try legacySeedFromBip39(mnemonic: words), try legacySeedFromBip39(mnemonic: valid))
    }

    /// As before this check: any non-blank list derives a wallet.
    func testSingleWordDerives() {
        XCTAssertNoThrow(try legacySeedFromBip39(mnemonic: ["a"]))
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
