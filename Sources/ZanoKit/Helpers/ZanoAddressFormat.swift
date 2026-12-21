import Foundation
import HsCryptoKit

/// A Zano address checked without the library: CryptoNote base58 (8-byte blocks of 11
/// characters), a known prefix, the length of its parts and the checksum (the first 4 bytes of
/// Keccak-256, original padding, over prefix and payload). The library also checks that the keys
/// are curve points; this does not. The fallback of the library's check while its lock is held.
enum ZanoAddressFormat {
    private static let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".utf8)
    private static let alphabetIndex: [UInt8: UInt64] = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($1, UInt64($0)) })

    /// The number of characters that encode a block of 0...8 bytes.
    private static let encodedBlockSizes = [0, 2, 3, 5, 6, 7, 9, 10, 11]

    private static let keysSize = 64 // spend and view public keys
    private static let checksumSize = 4
    private static let maxPaymentIdSize = 255
    private static let auditableFlag: UInt8 = 0x01

    private enum Kind {
        case regular, auditable, integrated, auditableIntegrated, integratedV2
    }

    /// The mainnet varint prefixes (currency_config.h), each confirmed against the bundled
    /// library's `getAddressInfo`. The testnet ones could not be confirmed (the library is a
    /// mainnet build), so other networks are rejected.
    private static let prefixes: [UInt64: Kind] = [
        0xC5: .regular, // "Zx": keys
        0x98C8: .auditable, // "aZx": keys, flags
        0x3678: .integrated, // "iZ": keys, payment id
        0x8A49: .auditableIntegrated, // "aiZX": keys, flags, payment id
        0x36F8: .integratedV2, // "iZ": keys, flags, payment id (may be empty)
    ]

    static func isValid(_ address: String, networkType: NetworkType) -> Bool {
        guard networkType == .mainnet,
              let data = decode(address),
              data.count > checksumSize,
              let (prefix, prefixSize) = readVarint(data),
              let kind = prefixes[prefix]
        else {
            return false
        }

        let body = data.prefix(data.count - checksumSize)
        guard Array(Sha3.keccak256(Data(body)).prefix(checksumSize)) == Array(data.suffix(checksumSize)) else {
            return false
        }

        let payload = Array(body.dropFirst(prefixSize))
        guard payload.count >= keysSize else { return false }

        let afterKeys = payload.count - keysSize
        let flags = payload.count > keysSize ? payload[keysSize] : nil

        switch kind {
        case .regular:
            return afterKeys == 0
        case .auditable:
            return afterKeys == 1 && flags == auditableFlag
        case .integrated:
            return afterKeys >= 1 && afterKeys <= maxPaymentIdSize
        case .auditableIntegrated:
            return flags == auditableFlag && afterKeys >= 2 && afterKeys <= 1 + maxPaymentIdSize
        case .integratedV2:
            return (flags == 0 || flags == auditableFlag) && afterKeys >= 1 && afterKeys <= 1 + maxPaymentIdSize
        }
    }

    private static func decode(_ string: String) -> [UInt8]? {
        let chars = Array(string.utf8)
        guard !chars.isEmpty else { return nil }

        var bytes = [UInt8]()
        var start = 0

        while start < chars.count {
            let block = chars[start ..< min(start + 11, chars.count)]
            guard let size = encodedBlockSizes.firstIndex(of: block.count) else { return nil }

            var value: UInt64 = 0
            for char in block {
                guard let digit = alphabetIndex[char] else { return nil }

                let (shifted, overflow1) = value.multipliedReportingOverflow(by: 58)
                let (sum, overflow2) = shifted.addingReportingOverflow(digit)
                guard !overflow1, !overflow2 else { return nil }

                value = sum
            }

            if size < 8, value >> (UInt64(size) * 8) != 0 {
                return nil
            }

            for shift in stride(from: (size - 1) * 8, through: 0, by: -8) {
                bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
            }

            start += 11
        }

        return bytes
    }

    private static func readVarint(_ data: [UInt8]) -> (UInt64, Int)? {
        var value: UInt64 = 0

        for (index, byte) in data.prefix(9).enumerated() {
            value |= UInt64(byte & 0x7F) << (7 * UInt64(index))
            if byte & 0x80 == 0 {
                return (value, index + 1)
            }
        }

        return nil
    }
}
