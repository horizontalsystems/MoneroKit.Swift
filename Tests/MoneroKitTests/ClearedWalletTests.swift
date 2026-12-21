import HsToolKit
@testable import MoneroKit
import XCTest

/// The kit clears the secret after the first open. A restore from the cleared wallet would
/// create a wallet anyone can derive, so it must be refused, and no wallet file created.
final class ClearedWalletTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testEmptyBip39SeedIsRejected() {
        XCTAssertThrowsError(try legacySeedFromBip39(mnemonic: [])) { error in
            XCTAssertEqual(error as? MoneroKitError, .invalidSeed)
        }
    }

    func testClearMarksEveryWalletAsCleared() {
        let wallets: [MoneroWallet] = [
            .bip39(seed: ["abandon"], passphrase: "p"),
            .legacy(seed: ["abbey"], passphrase: ""),
            .polyseed(seed: ["abandon"], passphrase: ""),
            .watch(address: "address", viewKey: "key"),
        ]

        for var wallet in wallets {
            XCTAssertFalse(wallet.isCleared)
            wallet.clear()
            XCTAssertTrue(wallet.isCleared)
        }

        XCTAssertTrue(MoneroWallet.watch(address: "address", viewKey: "").isCleared)
    }

    // The native library is linked, but no wallet or node is needed: the start stops before.
    func testStartWithoutFilesThrowsAndCreatesNoWallet() throws {
        let core = try MoneroCore(
            wallet: .bip39(seed: [], passphrase: ""),
            account: 0,
            initialBalance: nil,
            walletPath: directory.appendingPathComponent("wallet").path,
            walletPassword: "password",
            node: Node(url: XCTUnwrap(URL(string: "http://127.0.0.1:1")), isTrusted: false),
            restoreHeight: 0,
            networkType: .mainnet,
            reachabilityManager: ReachabilityManager(),
            logger: nil,
            moneroCoreLogLevel: nil
        )

        XCTAssertThrowsError(try core.start()) { error in
            guard case MoneroCoreError.seedRequired = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        core.stop()

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testKitRejectsAClearedWallet() throws {
        let node = try Node(url: XCTUnwrap(URL(string: "http://127.0.0.1:1")), isTrusted: false)

        XCTAssertThrowsError(try Kit(wallet: .legacy(seed: [], passphrase: ""), account: 0, walletId: UUID().uuidString, node: node, reachabilityManager: ReachabilityManager(), logger: nil)) { error in
            XCTAssertEqual(error as? MoneroKitError, .invalidSeed)
        }
    }
}
