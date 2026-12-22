import Foundation
import GRDB

class GrdbStorage {
    let dbPool: DatabasePool

    /// Throws when the database cannot be opened or migrated. Nothing is deleted or repaired here:
    /// the caller decides what to do with a database that does not open.
    init(databaseFilePath: String) throws {
        var configuration = Configuration()
        // The pool of a kit that is being replaced may still be closing on the same file.
        configuration.busyMode = .timeout(1)

        dbPool = try DatabasePool(path: databaseFilePath, configuration: configuration)

        try migrator.migrate(dbPool)
    }

    var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("createTransactions") { db in
            try db.create(table: Transaction.databaseTableName) { t in
                t.column(Transaction.Columns.uid.name, .text).notNull()
                t.column(Transaction.Columns.hash.name, .text).notNull()
                t.column(Transaction.Columns.type.name, .integer).notNull()
                t.column(Transaction.Columns.blockHeight.name, .integer).notNull()
                t.column(Transaction.Columns.amount.name, .integer).notNull()
                t.column(Transaction.Columns.fee.name, .integer).notNull()
                t.column(Transaction.Columns.isPending.name, .boolean).notNull()
                t.column(Transaction.Columns.isFailed.name, .boolean).notNull()
                t.column(Transaction.Columns.timestamp.name, .integer).notNull()
                t.column(Transaction.Columns.recipientAddress.name, .text)

                t.primaryKey([Transaction.Columns.hash.name], onConflict: .replace)
            }
        }

        migrator.registerMigration("createSubAddresses") { db in
            try db.create(table: SubAddress.databaseTableName) { t in
                t.column(SubAddress.Columns.address.name, .text).notNull()

                t.primaryKey([SubAddress.Columns.address.name], onConflict: .replace)
            }
        }

        migrator.registerMigration("createBlockHeifhts") { db in
            try db.create(table: BlockHeights.databaseTableName) { t in
                t.column(BlockHeights.Columns.id.name, .text).notNull()
                t.column(BlockHeights.Columns.daemonHeight.name, .text).notNull()
                t.column(BlockHeights.Columns.walletHeight.name, .text).notNull()

                t.primaryKey([BlockHeights.Columns.id.name], onConflict: .replace)
            }
        }

        migrator.registerMigration("addIndexToSubAddress") { db in
            try db.drop(table: SubAddress.databaseTableName)

            try db.create(table: SubAddress.databaseTableName) { t in
                t.column(SubAddress.Columns.address.name, .text).notNull()
                t.column(SubAddress.Columns.index.name, .integer).notNull()
                t.column(SubAddress.Columns.transactionsCount.name, .integer).notNull()

                t.primaryKey([SubAddress.Columns.address.name], onConflict: .replace)
            }
        }

        migrator.registerMigration("addNoteToTransactions") { db in
            try db.alter(table: Transaction.databaseTableName) { t in
                t.add(column: Transaction.Columns.note.name, .text)
            }
        }

        migrator.registerMigration("createBalance") { db in
            try db.create(table: Balance.databaseTableName) { t in
                t.column(Balance.Columns.id.name, .text).notNull()
                t.column(Balance.Columns.all.name, .text).notNull()
                t.column(Balance.Columns.unlocked.name, .text).notNull()

                t.primaryKey([Balance.Columns.id.name], onConflict: .replace)
            }
        }

        migrator.registerMigration("createPrivateTxData") { db in
            try db.create(table: PrivateTxData.databaseTableName) { t in
                t.column(PrivateTxData.Columns.txHash.name, .text).notNull()
                t.column(PrivateTxData.Columns.txKey.name, .text).notNull()
                t.column(PrivateTxData.Columns.recipientAddress.name, .text).notNull()

                t.primaryKey([PrivateTxData.Columns.txHash.name], onConflict: .replace)
            }
        }

        // Pre-accounts databases only ever held account 0, so defaulting the new column to 0
        // keeps existing wallets intact after the app updates.
        migrator.registerMigration("addAccounts") { db in
            try db.alter(table: Transaction.databaseTableName) { t in
                t.add(column: Transaction.Columns.accountIndex.name, .integer).notNull().defaults(to: 0)
            }

            try db.alter(table: SubAddress.databaseTableName) { t in
                t.add(column: SubAddress.Columns.accountIndex.name, .integer).notNull().defaults(to: 0)
            }

            try db.create(table: Account.databaseTableName) { t in
                t.column(Account.Columns.index.name, .integer).notNull()
                t.column(Account.Columns.label.name, .text)
                t.column(Account.Columns.all.name, .integer).notNull()
                t.column(Account.Columns.unlocked.name, .integer).notNull()

                t.primaryKey([Account.Columns.index.name], onConflict: .replace)
            }
        }

        // An inter-account transfer produces two history entries with the same hash - one
        // outgoing leg on the source account, one incoming on the destination. A hash-only
        // key made the second insert overwrite the first. The table is a cache of wallet2
        // state (fully rebuilt on every refresh), so it is dropped rather than migrated.
        migrator.registerMigration("transactionsPerAccountKey") { db in
            try db.drop(table: Transaction.databaseTableName)

            try db.create(table: Transaction.databaseTableName) { t in
                t.column(Transaction.Columns.uid.name, .text).notNull()
                t.column(Transaction.Columns.hash.name, .text).notNull()
                t.column(Transaction.Columns.type.name, .integer).notNull()
                t.column(Transaction.Columns.blockHeight.name, .integer).notNull()
                t.column(Transaction.Columns.amount.name, .integer).notNull()
                t.column(Transaction.Columns.fee.name, .integer).notNull()
                t.column(Transaction.Columns.isPending.name, .boolean).notNull()
                t.column(Transaction.Columns.isFailed.name, .boolean).notNull()
                t.column(Transaction.Columns.timestamp.name, .integer).notNull()
                t.column(Transaction.Columns.note.name, .text)
                t.column(Transaction.Columns.recipientAddress.name, .text)
                t.column(Transaction.Columns.accountIndex.name, .integer).notNull().defaults(to: 0)

                t.primaryKey([Transaction.Columns.hash.name, Transaction.Columns.accountIndex.name], onConflict: .replace)
            }
        }

        // Marks a reset whose native files may not be removed yet. Databases of 0.2.13 get the
        // table empty: their files are never removed at init.
        migrator.registerMigration("createResetMarker") { db in
            try db.create(table: Self.resetMarkerTable) { t in
                t.column("id", .text).notNull().primaryKey(onConflict: .replace)
            }
        }

        return migrator
    }

    static let resetMarkerTable = "reset_marker"

    /// True between the start of a reset (`clearStorage`) and `clearResetMarker`, which runs once
    /// the native wallet files are removed.
    func isResetPending() throws -> Bool {
        try dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(Self.resetMarkerTable)") ?? 0 > 0
        }
    }

    func clearResetMarker() throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM \(Self.resetMarkerTable)")
        }
    }

    /// Clears what the wallet reports again after a restore, and marks the reset as started in the
    /// same transaction: the next start (`Kit.startCore`) removes the native files if this reset
    /// could not.
    func clearStorage() throws {
        try dbPool.write { db in
            try db.execute(sql: "INSERT INTO \(Self.resetMarkerTable) (id) VALUES ('reset')")
            try Transaction.deleteAll(db)
            try Balance.deleteAll(db)
            try BlockHeights.deleteAll(db)
            try SubAddress.deleteAll(db)
            // PrivateTxData stays: transaction keys cannot be read from the wallet file again.
            try Account.deleteAll(db)
        }
    }

    func transaction(byHash: String) throws -> Transaction? {
        try dbPool.read { db in
            try Transaction.filter(Transaction.Columns.hash == byHash).fetchOne(db)
        }
    }

    func transactions(fromTimestamp: Int?, descending: Bool, type: TransactionFilterType?, limit: Int?, accountIndex: Int) throws -> [Transaction] {
        try dbPool.read { db in
            var query = Transaction
                .filter(Transaction.Columns.accountIndex == accountIndex)
                .order(descending ? Transaction.Columns.timestamp.desc : Transaction.Columns.timestamp.asc)

            if let fromTimestamp {
                query = query.filter(descending ? Transaction.Columns.timestamp < fromTimestamp : Transaction.Columns.timestamp > fromTimestamp)
            }

            if let type {
                query = query.filter(type.types.contains(Transaction.Columns.type))
            }

            if let limit {
                query = query.limit(limit)
            }

            return try query.fetchAll(db)
        }
    }

    /// The transfers to self, of all accounts, whose amount is known.
    func selfSendTransactions() throws -> [Transaction] {
        try dbPool.read { db in
            try Transaction
                .filter(Transaction.Columns.type == TransactionType.sentToSelf && Transaction.Columns.amount > 0)
                .fetchAll(db)
        }
    }

    func update(transactions: [Transaction]) throws {
        try dbPool.write { db in
            try Transaction.deleteAll(db)

            for transaction in transactions {
                try transaction.insert(db)
            }
        }
    }

    // Scoped to one account so a refresh of the active account cannot wipe the
    // other accounts' addresses.
    func update(subAddresses: [SubAddress], accountIndex: Int) throws {
        try dbPool.write { db in
            try SubAddress.filter(SubAddress.Columns.accountIndex == accountIndex).deleteAll(db)
            for subAddress in subAddresses {
                try subAddress.insert(db)
            }
        }
    }

    func add(subAddress: SubAddress) throws {
        try dbPool.write { db in
            try subAddress.insert(db)
        }
    }

    func update(accounts: [Account]) throws {
        try dbPool.write { db in
            try Account.deleteAll(db)
            for account in accounts {
                try account.insert(db)
            }
        }
    }

    func getAccounts() throws -> [Account] {
        try dbPool.read { db in
            try Account.order(Account.Columns.index.asc).fetchAll(db)
        }
    }

    func update(balance: Balance) throws {
        try dbPool.write { db in
            try Balance.deleteAll(db)
            try balance.insert(db)
        }
    }

    func update(blockHeights: BlockHeights) throws {
        try dbPool.write { db in
            try BlockHeights.deleteAll(db)
            try blockHeights.insert(db)
        }
    }

    /// Replaces every address's transaction count; addresses missing from `counts` get 0.
    /// - Parameter counts: account index -> address index -> transaction count
    func update(addressTransactionCounts counts: [Int: [Int: Int]]) throws {
        try dbPool.write { db in
            try SubAddress.updateAll(db, [SubAddress.Columns.transactionsCount.set(to: 0)])

            for (accountIndex, accountCounts) in counts {
                for (index, count) in accountCounts {
                    try SubAddress
                        .filter(SubAddress.Columns.index == index && SubAddress.Columns.accountIndex == accountIndex)
                        .updateAll(db, [SubAddress.Columns.transactionsCount.set(to: count)])
                }
            }
        }
    }

    func getAllAddresses() throws -> [SubAddress] {
        try dbPool.read { db in
            try SubAddress.order(SubAddress.Columns.index.asc).fetchAll(db)
        }
    }

    func getBalance() throws -> Balance? {
        try dbPool.read { db in
            try Balance.fetchOne(db)
        }
    }

    func getBlockHeights() throws -> BlockHeights? {
        try dbPool.read { db in
            try BlockHeights.fetchOne(db)
        }
    }

    func savePrivateTxData(_ rows: [PrivateTxData]) throws {
        guard !rows.isEmpty else { return }

        try dbPool.write { db in
            for row in rows {
                try row.insert(db)
            }
        }
    }

    func allPrivateTxData() throws -> [String: PrivateTxData] {
        try dbPool.read { db in
            try PrivateTxData.fetchAll(db).reduce(into: [:]) { $0[$1.txHash] = $1 }
        }
    }
}
