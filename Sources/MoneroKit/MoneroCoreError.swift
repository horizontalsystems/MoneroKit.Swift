import Foundation

public enum MoneroCoreError: Error {
    case walletNotInitialized
    case walletRecoveryFailed(String)
    case restoreHeightDontMatch
    case daemonInitFailed(String)
    case walletStatusError(String?)
    case insufficientFunds(String)
    case invalidSelectedInputs(String)
    case transactionEstimationFailed(String)
    case transactionSendFailed(String)
    case transactionCommitFailed(String)
    /// An exception of the native library. The payload is a fixed text, not the native message.
    case nativeException(String)
    /// The wallet files are missing or must be replaced, and the seed was already cleared from
    /// memory after the first open: a new kit created with the seed restores the wallet.
    case seedRequired

    static func match(_ errorStr: String) -> MoneroCoreError? {
        let pattern = #"^not enough money to transfer, overall balance only (\d+\.\d+), sent amount \d+\.\d+$"#

        do {
            let regex = try NSRegularExpression(pattern: pattern, options: [])
            let nsString = errorStr as NSString
            let results = regex.matches(in: errorStr, options: [], range: NSRange(location: 0, length: nsString.length))

            if let match = results.first {
                // Extract the captured group (balance value)
                let balanceRange = match.range(at: 1)
                if balanceRange.location != NSNotFound {
                    let balance = nsString.substring(with: balanceRange)
                    return .insufficientFunds(balance)
                }
            }
        } catch {}

        return nil
    }
}

/// Every payload thrown by the kit is a fixed text written here, never a native message, so the
/// description is safe to show and to log.
extension MoneroCoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .walletNotInitialized: return "The wallet is not open"
        case .restoreHeightDontMatch: return "The wallet must be restored again"
        case .seedRequired: return "The wallet must be restored from its seed. Restart the app to restore it."
        case let .walletStatusError(message): return message ?? "Wallet error"
        case let .insufficientFunds(balance): return "Insufficient funds, available: \(balance)"
        case let .walletRecoveryFailed(message), let .daemonInitFailed(message), let .invalidSelectedInputs(message),
             let .transactionEstimationFailed(message), let .transactionSendFailed(message), let .transactionCommitFailed(message),
             let .nativeException(message):
            return message
        }
    }
}
