public enum MoneroWallet {
    case bip39(seed: [String], passphrase: String)
    case legacy(seed: [String], passphrase: String)
    case polyseed(seed: [String], passphrase: String)
    case watch(address: String, viewKey: String)

    /// True after `clear()`, for a blank seed (`isBlankSeed`), or for an address or view key of
    /// whitespace only: such a wallet cannot be restored.
    var isCleared: Bool {
        switch self {
        case let .bip39(seed, _), let .legacy(seed, _), let .polyseed(seed, _): return isBlankSeed(seed)
        case let .watch(address, viewKey): return Self.isBlank(address) || Self.isBlank(viewKey)
        }
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    mutating func clear() {
        switch self {
        case .bip39:
            self = .bip39(seed: [], passphrase: "")
        case .legacy:
            self = .legacy(seed: [], passphrase: "")
        case .polyseed:
            self = .polyseed(seed: [], passphrase: "")
        case .watch:
            self = .watch(address: "", viewKey: "")
        }
    }
}
