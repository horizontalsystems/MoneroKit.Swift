import GRDB
import XCTest
@testable import ZanoKit

/// Opens a database as 0.2.13 left it. The migrations are copied from 0.2.13 with literal table
/// and column names, so that a renamed table or column in the new code is caught here.
final class LegacyDatabaseTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private static func migrator0213() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("createAssets") { db in
            try db.create(table: "assets") { t in
                t.column("assetId", .text).notNull()
                t.column("ticker", .text).notNull()
                t.column("fullName", .text).notNull()
                t.column("decimalPoint", .integer).notNull()
                // Store as TEXT to handle UInt64 values > Int64.max
                t.column("totalMaxSupply", .text).notNull()
                t.column("currentSupply", .text).notNull()
                t.column("metaInfo", .text)

                t.primaryKey(["assetId"], onConflict: .replace)
            }
        }

        migrator.registerMigration("createBalances") { db in
            try db.create(table: "balances") { t in
                t.column("assetId", .text).notNull()
                t.column("total", .integer).notNull()
                t.column("unlocked", .integer).notNull()
                t.column("awaitingIn", .integer).notNull()
                t.column("awaitingOut", .integer).notNull()

                t.primaryKey(["assetId"], onConflict: .replace)
            }
        }

        migrator.registerMigration("createTransactions") { db in
            try db.create(table: "transactions") { t in
                t.column("uid", .text).notNull()
                t.column("hash", .text).notNull()
                t.column("assetId", .text).notNull()
                t.column("type", .integer).notNull()
                t.column("blockHeight", .integer).notNull()
                t.column("amount", .integer).notNull()
                t.column("fee", .integer).notNull()
                t.column("isPending", .boolean).notNull()
                t.column("isFailed", .boolean).notNull()
                t.column("timestamp", .integer).notNull()
                t.column("note", .text)
                t.column("recipientAddress", .text)

                // Primary key is hash + assetId since one tx can transfer multiple assets
                t.primaryKey(["hash", "assetId"], onConflict: .replace)
            }
        }

        migrator.registerMigration("createBlockHeights") { db in
            try db.create(table: "BlockHeights") { t in
                t.column("id", .text).notNull()
                t.column("daemonHeight", .integer).notNull()
                t.column("walletHeight", .integer).notNull()

                t.primaryKey(["id"], onConflict: .replace)
            }
        }

        migrator.registerMigration("createSentTransfers") { db in
            try db.create(table: "sent_transfers") { t in
                t.column("txHash", .text).notNull()
                t.column("assetId", .text).notNull()
                t.column("amount", .integer).notNull()
                t.column("address", .text).notNull()

                t.primaryKey(["txHash"], onConflict: .replace)
            }
        }

        migrator.registerMigration("createWalletInfo") { db in
            try db.create(table: "wallet_info") { t in
                t.column("id", .text).notNull()
                t.column("creationTimestampText", .text).notNull()

                t.primaryKey(["id"], onConflict: .replace)
            }
        }

        return migrator
    }

    func testOpensDatabaseOf0213() throws {
        let path = directory.appendingPathComponent("storage").path

        var pool: DatabasePool? = try DatabasePool(path: path)
        try Self.migrator0213().migrate(XCTUnwrap(pool))
        try XCTUnwrap(pool).write { db in
            // The values as 0.2.13 wrote them: supplies and the timestamp as text, NULL meta info
            // and note.
            try db.execute(sql: "INSERT INTO assets (assetId, ticker, fullName, decimalPoint, totalMaxSupply, currentSupply, metaInfo) VALUES (?, ?, ?, ?, ?, ?, ?)", arguments: ["asset", "T", "Token", 12, String(UInt64.max), "7", nil])
            try db.execute(sql: "INSERT INTO balances (assetId, total, unlocked, awaitingIn, awaitingOut) VALUES (?, ?, ?, ?, ?)", arguments: ["asset", 1_234_567_890_123, 42, 0, 0])
            try db.execute(sql: "INSERT INTO transactions (uid, hash, assetId, type, blockHeight, amount, fee, isPending, isFailed, timestamp, note, recipientAddress) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", arguments: ["uid", "hash", "asset", 2, 100, 5, 1, false, false, 1_700_000_000, nil, nil])
            try db.execute(sql: "INSERT INTO BlockHeights (id, daemonHeight, walletHeight) VALUES (?, ?, ?)", arguments: ["single-row-id", 3_500_000, 3_400_000])
            try db.execute(sql: "INSERT INTO sent_transfers (txHash, assetId, amount, address) VALUES (?, ?, ?, ?)", arguments: ["hash", "asset", 5, "recipient"])
            try db.execute(sql: "INSERT INTO wallet_info (id, creationTimestampText) VALUES (?, ?)", arguments: ["single-row-id", "1700000000"])
        }
        pool = nil

        let storage = try GrdbStorage(databaseFilePath: path)

        let asset = try XCTUnwrap(storage.getAllAssets().first)
        XCTAssertEqual(asset.totalMaxSupply, .max)
        XCTAssertEqual(asset.currentSupply, 7)
        XCTAssertNil(asset.metaInfo)

        let balance = try XCTUnwrap(storage.getBalance(forAssetId: "asset"))
        XCTAssertEqual(balance.total, 1_234_567_890_123)
        XCTAssertEqual(balance.unlocked, 42)

        let transaction = try XCTUnwrap(storage.transactions().first)
        XCTAssertEqual(transaction.hash, "hash")
        XCTAssertEqual(transaction.type, .outgoing)
        XCTAssertEqual(transaction.blockHeight, 100)
        XCTAssertNil(transaction.note)
        XCTAssertNil(transaction.recipientAddress)

        let blockHeights = try XCTUnwrap(storage.getBlockHeights())
        XCTAssertEqual(blockHeights.daemonHeight, 3_500_000)
        XCTAssertEqual(blockHeights.walletHeight, 3_400_000)

        XCTAssertEqual(try storage.allSentTransfers().first?.address, "recipient")
        XCTAssertEqual(try storage.getCreationTimestamp(), 1_700_000_000)
    }
}
