import HsToolKit
import XCTest
@testable import ZanoKit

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
        XCTAssertThrowsError(try secretDerivationFromBip39(mnemonic: [])) { error in
            XCTAssertEqual(error as? ZanoKitError, .invalidSeed)
        }
    }

    func testClearMarksTheWalletAsClearedAndKeepsNoTimestamp() {
        var bip39 = ZanoWallet.bip39(seed: ["abandon"], passphrase: "p", creationTimestamp: 1_700_000_000)
        XCTAssertFalse(bip39.isCleared)
        XCTAssertEqual(bip39.creationTimestamp, 1_700_000_000)
        bip39.clear()
        XCTAssertTrue(bip39.isCleared)

        var legacy = ZanoWallet.legacy(seed: ["word"], passphrase: "")
        XCTAssertNil(legacy.creationTimestamp)
        legacy.clear()
        XCTAssertTrue(legacy.isCleared)
    }

    // The native library starts (it writes its log), but no node is needed: the start stops
    // before the restore.
    func testStartWithoutFilesThrowsAndCreatesNoWallet() throws {
        let walletPath = directory.appendingPathComponent("wallet").path
        let core = try ZanoCore(
            wallet: .bip39(seed: [], passphrase: "", creationTimestamp: 0),
            walletPath: walletPath,
            workingDir: directory.path,
            walletPassword: "password",
            daemonAddress: "https://127.0.0.1:1",
            networkType: .mainnet,
            reachabilityManager: ReachabilityManager(),
            logger: nil,
            zanoCoreLogLevel: nil,
            storedCreationTimestamp: nil,
            pinnedAssetIds: [],
            onFirstRestore: nil
        )

        XCTAssertThrowsError(try core.start()) { error in
            guard case ZanoCoreError.seedRequired = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        core.stop()

        let files = try FileManager.default.subpathsOfDirectory(atPath: directory.path)
        XCTAssertFalse(files.contains { $0.hasPrefix("wallet") }, "\(files)")
    }
}
