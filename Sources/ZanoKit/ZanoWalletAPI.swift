import CZano
import Foundation
import HsToolKit

/// Wrapper for Zano PlainWallet C API with logging support
class ZanoWalletAPI {
    private let logger: Logger?

    init(logger: Logger?) {
        self.logger = logger
    }

    // MARK: - Logging Helpers

    // Method names and sizes only. Parameters and responses carry seeds, the secret derivation,
    // the password, addresses, and file paths that contain the wallet id (the password).

    private func logRequest(_ method: String) {
        logger?.debug("[ZANO API] \(method)")
    }

    private func logResponse(_ method: String, response: String?) {
        logger?.debug("[ZANO API] \(method) response: \(response.map { "\($0.utf8.count) bytes" } ?? "nil")")
    }

    // MARK: - Library Initialization

    /// Orders the static calls (fee, address checks, address and timestamp derivation, version)
    /// against init2 and deinit, which build and destroy the library's global state. It is held
    /// only for one native call, never across a call to another locked function.
    static let libraryLock = NSLock()

    static func locked<T>(_ body: () throws -> T) rethrows -> T {
        libraryLock.lock()
        defer { libraryLock.unlock() }
        return try body()
    }

    /// For the calls reachable from the UI (address check, fee estimate, version): nil at once
    /// whenever the lock is held by anyone (init2 or deinit, which can take seconds, or another
    /// static call for a moment), so the caller uses its fallback instead of blocking the main
    /// thread.
    static func lockedIfFree<T>(_ body: () throws -> T) rethrows -> T? {
        guard libraryLock.try() else { return nil }
        defer { libraryLock.unlock() }
        return try body()
    }

    /// The core's TX_DEFAULT_FEE: 0.01 ZANO. The fallback of a fee estimate, never charged.
    static let defaultFee: UInt64 = 10_000_000_000

    func initLibrary(daemonAddress: String, workingDir: String, logLevel: Int32) throws -> String? {
        // Split into host (preserving schema) and port separately so the C++ library
        // stores "https://host:port" as m_daemon_address, enabling SSL in check_connection().
        // This mirrors how react-native-zano calls ZANO_PlainWallet_init2.
        let (host, port) = ZanoWalletAPI.parseAddress(daemonAddress)

        logRequest("ZANO_PlainWallet_init2")

        let result = try Self.locked { try nativeString { ZANO_PlainWallet_init2(host, port, workingDir, logLevel) } }

        logResponse("ZANO_PlainWallet_init2", response: result)

        // "OK" the first time; ALREADY_EXISTS when the library is already up, which is usable.
        if let result, result != "OK" {
            let (response, error) = parseResponse(result)
            let returnCode = response?["return_code"] as? String

            if error != nil || (returnCode != nil && returnCode != "OK" && returnCode != "ALREADY_EXISTS") {
                throw ZanoCoreError.walletStatusError("The wallet library could not be started")
            }
        }

        return result
    }

    /// Parse a daemon address into (schemaAndHost, port).
    ///
    /// Keeps the schema in the host string so the C++ library stores
    /// "https://host:port" as m_daemon_address, which causes check_connection()
    /// to enable SSL. This mirrors how react-native-zano calls ZANO_PlainWallet_init2.
    ///
    ///   "https://node.zano.org:443"  → ("https://node.zano.org", "443")
    ///   "https://node.zano.org"      → ("https://node.zano.org", "443")
    ///   "http://node.zano.org:8081"  → ("http://node.zano.org", "8081")
    static func parseAddress(_ address: String) -> (host: String, port: String) {
        for schema in ["https://", "http://"] {
            if address.hasPrefix(schema) {
                let afterSchema = String(address.dropFirst(schema.count))
                // Strip any path component, keep only authority (host[:port])
                let authority = afterSchema.components(separatedBy: "/").first ?? afterSchema
                if let colonIdx = authority.lastIndex(of: ":") {
                    let portStr = String(authority[authority.index(after: colonIdx)...])
                    let hostOnly = String(authority[..<colonIdx])
                    if !portStr.isEmpty {
                        return (schema + hostOnly, portStr)
                    }
                }
                let defaultPort = schema.hasPrefix("https") ? "443" : "80"
                return (schema + authority, defaultPort)
            }
        }
        // No schema: split on last ":"
        if let colonIdx = address.lastIndex(of: ":") {
            let host = String(address[..<colonIdx])
            let port = String(address[address.index(after: colonIdx)...])
            if !host.isEmpty, !port.isEmpty { return (host, port) }
        }
        return (address, "8081")
    }

    // MARK: - Wallet Existence Check

    func walletExists(path: String) throws -> Bool {
        logRequest("ZANO_PlainWallet_isWalletExist")
        return try nativeCall { ZANO_PlainWallet_isWalletExist(path) }
    }

    // MARK: - Wallet Open

    func openWallet(path: String, password: String) throws -> String? {
        logRequest("ZANO_PlainWallet_open")

        let result = try nativeString { ZANO_PlainWallet_open(path, password) }

        logResponse("ZANO_PlainWallet_open", response: result)
        return result
    }

    // MARK: - Wallet Restore (Legacy)

    func restoreWallet(seed: String, path: String, password: String, passphrase: String) throws -> String? {
        logRequest("ZANO_PlainWallet_restore")

        let result = try nativeString { ZANO_PlainWallet_restore(seed, path, password, passphrase) }

        logResponse("ZANO_PlainWallet_restore", response: result)
        return result
    }

    // MARK: - Sync Call (for global operations like restore_from_derivations)

    func syncCall(method: String, instanceId: UInt64, params: String) throws -> String? {
        logRequest("ZANO_PlainWallet_syncCall(\(method))")

        let result = try nativeString { ZANO_PlainWallet_syncCall(method, instanceId, params) }

        logResponse("ZANO_PlainWallet_syncCall(\(method))", response: result)
        return result
    }

    // MARK: - Wallet Invoke (for wallet-specific operations)

    func invoke(walletId: Int64, method: String, params: [String: Any]? = nil) throws -> String? {
        var request: [String: Any] = ["method": method]
        if let params {
            request["params"] = params
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: request),
              let jsonString = String(data: jsonData, encoding: .utf8)
        else {
            // Thrown, not nil: nothing was sent, and nil would read as an unknown outcome.
            logger?.error("Failed to serialize invoke request for method: \(method)")
            throw ZanoCoreError.walletStatusError("The request could not be built")
        }

        logRequest("ZANO_PlainWallet_invoke(\(method))")

        let result = try nativeString { ZANO_PlainWallet_invoke(walletId, jsonString) }

        logResponse("ZANO_PlainWallet_invoke(\(method))", response: result)
        return result
    }

    // MARK: - Wallet Status

    func getWalletStatus(walletId: Int64) throws -> String? {
        logRequest("ZANO_PlainWallet_getWalletStatus")

        let result = try nativeString { ZANO_PlainWallet_getWalletStatus(walletId) }

        logResponse("ZANO_PlainWallet_getWalletStatus", response: result)
        return result
    }

    // MARK: - Close Wallet

    func closeWallet(walletId: Int64) {
        logRequest("ZANO_PlainWallet_closeWallet")

        do {
            let result = try nativeString { ZANO_PlainWallet_closeWallet(walletId) }
            logResponse("ZANO_PlainWallet_closeWallet", response: result)
        } catch {
            logger?.nativeError(error, context: "closeWallet")
        }
    }

    /// Shuts the library down. Closes any wallet still open in it.
    func deinitLibrary() {
        logRequest("ZANO_PlainWallet_deinit")

        do {
            try Self.locked { try nativeCall { ZANO_PlainWallet_deinit() } }
        } catch {
            logger?.nativeError(error, context: "deinit")
        }
    }

    // MARK: - Address Validation

    enum AddressInfo {
        /// The library lock is held by someone else (see `lockedIfFree`).
        case busy
        case result(String?)
    }

    func getAddressInfo(address: String) throws -> AddressInfo {
        logRequest("ZANO_PlainWallet_getAddressInfo")

        guard let result = try Self.lockedIfFree({ try nativeString { ZANO_PlainWallet_getAddressInfo(address) } }) else {
            return .busy
        }

        logResponse("ZANO_PlainWallet_getAddressInfo", response: result)
        return .result(result)
    }

    // MARK: - Fee Estimation

    /// The fee a send uses: waits for init2 or deinit to finish, never a fallback. Off the main
    /// thread only.
    static func estimateFee(priority: UInt64) throws -> UInt64 {
        try locked { try nativeCall { ZANO_PlainWallet_getCurrentTxFee(priority) } }
    }

    /// nil at once while the library lock is held by anyone (see `lockedIfFree`).
    static func estimateFeeIfFree(priority: UInt64) throws -> UInt64? {
        try lockedIfFree { try nativeCall { ZANO_PlainWallet_getCurrentTxFee(priority) } }
    }

    // MARK: - Timestamp from Seed Word

    /// Get timestamp embedded in the last word of a legacy Zano seed
    static func getTimestampFromWord(_ word: String) throws -> UInt64 {
        var passwordUsed = false

        do {
            return try locked { try nativeCall { ZANO_getTimestampFromWord(word, &passwordUsed) } }
        } catch {
            // The native message quotes the seed word.
            throw ZanoKitError.invalidSeed
        }
    }

    // MARK: - Address Generation

    /// Derive a Zano address from a legacy seed phrase (25 or 26 words)
    static func generateAddress(seed: String, seedPassword: String) throws -> String? {
        let result = try locked { try nativeString { ZANO_generateAddress(seed, seedPassword) } }
        return result.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Derive a Zano address from a 32-byte secret derivation hex (BIP39 path)
    static func generateAddress(secretDerivationHex: String, isAuditable: Bool) throws -> String? {
        let result = try locked { try nativeString { ZANO_generateAddressFromDerivation(secretDerivationHex, isAuditable) } }
        return result.flatMap { $0.isEmpty ? nil : $0 }
    }
}

// MARK: - Response Parsing Helpers

extension ZanoWalletAPI {
    /// Parse a JSON response and extract the result
    func parseResponse(_ json: String?) -> (result: [String: Any]?, error: (code: Int, message: String)?) {
        guard let json,
              let data = json.data(using: .utf8),
              let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return (nil, (code: -1, message: "Invalid JSON response"))
        }

        // Check for error
        if let error = response["error"] as? [String: Any] {
            let code = error["code"] as? Int ?? -1
            let message = error["message"] as? String ?? "Unknown error"
            return (nil, (code: code, message: message))
        }

        // Return result
        if let result = response["result"] as? [String: Any] {
            return (result, nil)
        }

        return (nil, nil)
    }

    /// The library's check, or whenever the library lock is held by anyone (see `lockedIfFree`),
    /// `ZanoAddressFormat.isValid`: prefix, length and checksum, without the key point checks of
    /// the library. Mainnet only: on another network the fallback rejects.
    func isValidAddress(_ address: String, networkType: NetworkType) -> Bool {
        let info: AddressInfo
        do {
            info = try getAddressInfo(address: address)
        } catch {
            return false
        }

        guard case let .result(resultJson) = info else {
            return ZanoAddressFormat.isValid(address, networkType: networkType)
        }

        guard let resultJson,
              let data = resultJson.data(using: .utf8),
              let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return false
        }
        return response["valid"] as? Bool ?? false
    }
}
