import GRDB
import XCTest
@testable import ZanoKit

final class GrdbStorageRoundTripTests: XCTestCase {
    private var directory: URL!
    private var storage: GrdbStorage!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        storage = try GrdbStorage(databaseFilePath: directory.appendingPathComponent("storage").path)
    }

    override func tearDownWithError() throws {
        storage = nil
        try FileManager.default.removeItem(at: directory)
    }

    private func transaction(blockHeight: UInt64, fee: UInt64) -> Transaction {
        Transaction(hash: "hash", assetId: ZanoAssetId, type: .outgoing, blockHeight: blockHeight, amount: 5, fee: fee, isPending: false, isFailed: false, timestamp: 1_700_000_000, note: "note", recipientAddress: nil)
    }

    func testBalanceAndBlockHeights() throws {
        XCTAssertEqual(try storage.getAllBalances().count, 0)
        XCTAssertNil(try storage.getBlockHeights())

        try storage.update(balances: [Balance(assetId: ZanoAssetId, total: 1_234_567_890_123, unlocked: 42)])
        try storage.update(blockHeights: BlockHeights(daemonHeight: 3_500_000, walletHeight: 3_400_000))

        let balance = try XCTUnwrap(storage.getBalance(forAssetId: ZanoAssetId))
        XCTAssertEqual(balance.total, 1_234_567_890_123)
        XCTAssertEqual(balance.unlocked, 42)

        let blockHeights = try XCTUnwrap(storage.getBlockHeights())
        XCTAssertEqual(blockHeights.daemonHeight, 3_500_000)
        XCTAssertEqual(blockHeights.walletHeight, 3_400_000)
    }

    // Supplies and the creation timestamp are stored as text and keep the full UInt64 range.
    func testTextColumns() throws {
        let asset = Asset(assetId: "id", ticker: "T", fullName: "Token", decimalPoint: 12, totalMaxSupply: .max, currentSupply: 7, metaInfo: nil)
        try storage.update(assets: [asset])
        try storage.saveCreationTimestamp(.max)

        let stored = try XCTUnwrap(storage.getAsset(byId: "id"))
        XCTAssertEqual(stored.totalMaxSupply, .max)
        XCTAssertEqual(stored.currentSupply, 7)
        XCTAssertEqual(stored.decimalPoint, 12)
        XCTAssertNil(stored.metaInfo)
        XCTAssertEqual(try storage.getCreationTimestamp(), .max)
    }

    func testValuesAboveInt64MaxAreClamped() throws {
        try storage.update(transactions: [transaction(blockHeight: .max, fee: .max)])
        try storage.update(blockHeights: BlockHeights(daemonHeight: .max, walletHeight: .max))

        let stored = try XCTUnwrap(storage.transaction(byHash: "hash"))
        XCTAssertEqual(stored.blockHeight, UInt64(Int64.max))
        XCTAssertEqual(stored.fee, UInt64(Int64.max))
        XCTAssertEqual(try storage.getBlockHeights()?.daemonHeight, UInt64(Int64.max))
    }

    // A default of 0 would look like a changed restore point and cause a rescan.
    func testCorruptCreationTimestampThrows() throws {
        try storage.saveCreationTimestamp(1)
        try storage.dbPool.write { db in
            try db.execute(sql: "UPDATE wallet_info SET creationTimestampText = 'x'")
        }

        XCTAssertThrowsError(try storage.getCreationTimestamp())
    }
}
