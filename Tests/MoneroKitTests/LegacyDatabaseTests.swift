import GRDB
@testable import MoneroKit
import XCTest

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

        migrator.registerMigration("createTransactions") { db in
            try db.create(table: "transactions") { t in
                t.column("uid", .text).notNull()
                t.column("hash", .text).notNull()
                t.column("type", .integer).notNull()
                t.column("blockHeight", .integer).notNull()
                t.column("amount", .integer).notNull()
                t.column("fee", .integer).notNull()
                t.column("isPending", .boolean).notNull()
                t.column("isFailed", .boolean).notNull()
                t.column("timestamp", .integer).notNull()
                t.column("recipientAddress", .text)

                t.primaryKey(["hash"], onConflict: .replace)
            }
        }

        migrator.registerMigration("createSubAddresses") { db in
            try db.create(table: "SubAddresss") { t in
                t.column("address", .text).notNull()

                t.primaryKey(["address"], onConflict: .replace)
            }
        }

        migrator.registerMigration("createBlockHeifhts") { db in
            try db.create(table: "BlockHeights") { t in
                t.column("id", .text).notNull()
                t.column("daemonHeight", .text).notNull()
                t.column("walletHeight", .text).notNull()

                t.primaryKey(["id"], onConflict: .replace)
            }
        }

        migrator.registerMigration("addIndexToSubAddress") { db in
            try db.drop(table: "SubAddresss")

            try db.create(table: "SubAddresss") { t in
                t.column("address", .text).notNull()
                t.column("index", .integer).notNull()
                t.column("transactionsCount", .integer).notNull()

                t.primaryKey(["address"], onConflict: .replace)
            }
        }

        migrator.registerMigration("addNoteToTransactions") { db in
            try db.alter(table: "transactions") { t in
                t.add(column: "note", .text)
            }
        }

        migrator.registerMigration("createBalance") { db in
            try db.create(table: "Balance") { t in
                t.column("id", .text).notNull()
                t.column("all", .text).notNull()
                t.column("unlocked", .text).notNull()

                t.primaryKey(["id"], onConflict: .replace)
            }
        }

        migrator.registerMigration("createPrivateTxData") { db in
            try db.create(table: "private_tx_data") { t in
                t.column("txHash", .text).notNull()
                t.column("txKey", .text).notNull()
                t.column("recipientAddress", .text).notNull()

                t.primaryKey(["txHash"], onConflict: .replace)
            }
        }

        // Pre-accounts databases only ever held account 0, so defaulting the new column to 0
        // keeps existing wallets intact after the app updates.
        migrator.registerMigration("addAccounts") { db in
            try db.alter(table: "transactions") { t in
                t.add(column: "accountIndex", .integer).notNull().defaults(to: 0)
            }

            try db.alter(table: "SubAddresss") { t in
                t.add(column: "accountIndex", .integer).notNull().defaults(to: 0)
            }

            try db.create(table: "accounts") { t in
                t.column("index", .integer).notNull()
                t.column("label", .text)
                t.column("all", .integer).notNull()
                t.column("unlocked", .integer).notNull()

                t.primaryKey(["index"], onConflict: .replace)
            }
        }

        // An inter-account transfer produces two history entries with the same hash - one
        // outgoing leg on the source account, one incoming on the destination. A hash-only
        // key made the second insert overwrite the first. The table is a cache of wallet2
        // state (fully rebuilt on every refresh), so it is dropped rather than migrated.
        migrator.registerMigration("transactionsPerAccountKey") { db in
            try db.drop(table: "transactions")

            try db.create(table: "transactions") { t in
                t.column("uid", .text).notNull()
                t.column("hash", .text).notNull()
                t.column("type", .integer).notNull()
                t.column("blockHeight", .integer).notNull()
                t.column("amount", .integer).notNull()
                t.column("fee", .integer).notNull()
                t.column("isPending", .boolean).notNull()
                t.column("isFailed", .boolean).notNull()
                t.column("timestamp", .integer).notNull()
                t.column("note", .text)
                t.column("recipientAddress", .text)
                t.column("accountIndex", .integer).notNull().defaults(to: 0)

                t.primaryKey(["hash", "accountIndex"], onConflict: .replace)
            }
        }

        return migrator
    }

    func testOpensDatabaseOf0213() throws {
        let path = directory.appendingPathComponent("storage").path

        var pool: DatabasePool? = try DatabasePool(path: path)
        try Self.migrator0213().migrate(XCTUnwrap(pool))
        try XCTUnwrap(pool).write { db in
            // The values as 0.2.13 wrote them: numbers bound to TEXT columns, NULL label and note.
            try db.execute(sql: "INSERT INTO Balance (id, \"all\", unlocked) VALUES (?, ?, ?)", arguments: ["single-row-id", Int64(1_234_567_890_123), Int64(42)])
            try db.execute(sql: "INSERT INTO BlockHeights (id, daemonHeight, walletHeight) VALUES (?, ?, ?)", arguments: ["single-row-id", 3_500_000, 3_400_000])
            try db.execute(sql: "INSERT INTO SubAddresss (address, \"index\", transactionsCount, accountIndex) VALUES (?, ?, ?, ?)", arguments: ["address0", 0, 2, 0])
            try db.execute(sql: "INSERT INTO accounts (\"index\", label, \"all\", unlocked) VALUES (?, ?, ?, ?)", arguments: [0, nil, 10, 5])
            try db.execute(sql: "INSERT INTO transactions (uid, hash, type, blockHeight, amount, fee, isPending, isFailed, timestamp, note, recipientAddress, accountIndex) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", arguments: ["uid", "hash", 1, 100, 5, 1, false, false, 1_700_000_000, nil, nil, 0])
            try db.execute(sql: "INSERT INTO private_tx_data (txHash, txKey, recipientAddress) VALUES (?, ?, ?)", arguments: ["hash", "key", "recipient"])
        }
        pool = nil

        let storage = try GrdbStorage(databaseFilePath: path)

        let balance = try XCTUnwrap(storage.getBalance())
        XCTAssertEqual(balance.all, 1_234_567_890_123)
        XCTAssertEqual(balance.unlocked, 42)

        let blockHeights = try XCTUnwrap(storage.getBlockHeights())
        XCTAssertEqual(blockHeights.daemonHeight, 3_500_000)
        XCTAssertEqual(blockHeights.walletHeight, 3_400_000)

        let address = try XCTUnwrap(storage.getAllAddresses().first)
        XCTAssertEqual(address.address, "address0")
        XCTAssertEqual(address.transactionsCount, 2)

        let account = try XCTUnwrap(storage.getAccounts().first)
        XCTAssertNil(account.label)
        XCTAssertEqual(account.all, 10)

        let transaction = try XCTUnwrap(storage.transactions(fromTimestamp: nil, descending: true, type: nil, limit: nil, accountIndex: 0).first)
        XCTAssertEqual(transaction.hash, "hash")
        XCTAssertEqual(transaction.type, .incoming)
        XCTAssertEqual(transaction.blockHeight, 100)
        XCTAssertNil(transaction.note)
        XCTAssertNil(transaction.recipientAddress)

        XCTAssertEqual(try storage.allPrivateTxData()["hash"]?.txKey, "key")

        // The upgrade adds the reset marker empty, so the wallet files stay.
        XCTAssertFalse(try storage.isResetPending())
    }
}
