import BigInt
import CMonero
import Foundation
import HdWalletKit
import HsToolKit

private let saltPrefix = "mnemonic"
private let coinType: UInt32 = 128
private let ed25519CurveOrderHex = "1000000000000000000000000000000014DEF9DEA2F79CD65812631A5CF5D3ED"

func stringFromCString(_ cString: UnsafePointer<Int8>!) -> String? {
    guard let cString else { return nil }
    let swiftString = String(cString: cString)
    MONERO_free(UnsafeMutableRawPointer(mutating: cString))
    return swiftString
}

/// True when no word has a letter or a digit (`isAlphabetic` or a numeric type): whitespace,
/// control, format and combining characters, variation selectors, Braille blank and the Hangul
/// fillers. Such a seed is a cleared one; any other list derives a wallet, as it always did.
func isBlankSeed(_ words: [String]) -> Bool {
    words.allSatisfy { word in
        !word.unicodeScalars.contains { scalar in
            !hangulFillers.contains(scalar.value) && (scalar.properties.isAlphabetic || scalar.properties.numericType != nil)
        }
    }
}

/// Category Lo, so alphabetic, but they show nothing.
private let hangulFillers: Set<UInt32> = [0x115F, 0x1160, 0x3164, 0xFFA0]

func legacySeedFromBip39(mnemonic: [String], passphrase: String = "") throws -> String {
    // Mnemonic.seed accepts any list, and a blank one (no words, or only whitespace and
    // invisible characters) gives a wallet anyone can derive. The words are not checked against
    // the BIP39 word lists or checksum: wallets imported from a backup file are not validated
    // by the app, and must keep deriving the wallet they always did.
    guard !isBlankSeed(mnemonic), let seed = Mnemonic.seed(mnemonic: mnemonic, prefix: saltPrefix, passphrase: passphrase) else {
        throw MoneroKitError.invalidSeed
    }

    let hdWallet = HDWallet(seed: seed, coinType: coinType, xPrivKey: HDExtendedKeyVersion.xprv.rawValue)
    let secp256kPrivateKey = try hdWallet.privateKey(account: 0, index: 0, chain: .external).raw
    let spendKey = Data(reduceECKey(secp256kPrivateKey.bytes))

    guard let legacySeed = try legacySeedFromKey(key: spendKey.hs.hex) else {
        throw MoneroKitError.invalidSeed
    }

    return legacySeed
}

func legacySeedFromKey(key: String) throws -> String? {
    try nativeString { MONERO_Wallet_bytesToWords(key) }
}

func reduceECKey(_ buffer: [UInt8]) -> [UInt8] {
    let curveOrder = BigUInt(ed25519CurveOrderHex, radix: 16)!
    let bigNumber = readBytes(buffer)

    var result = bigNumber % curveOrder

    // Convert result (BigUInt) to little-endian [UInt8] with 32 bytes
    var resultBuffer = [UInt8](repeating: 0, count: 32)
    for i in 0 ..< 32 {
        resultBuffer[i] = UInt8(result & 0xFF)
        result >>= 8
    }

    return resultBuffer
}

func readBytes(_ bytes: [UInt8]) -> BigUInt {
    var result = BigUInt(0)
    for (i, byte) in bytes.enumerated() {
        result += BigUInt(byte) << (8 * i)
    }
    return result
}
