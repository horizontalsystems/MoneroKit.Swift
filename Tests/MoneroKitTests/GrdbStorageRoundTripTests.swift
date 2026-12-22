import GRDB
@testable import MoneroKit
import XCTest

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
        Transaction(hash: "hash", type: .incoming, blockHeight: blockHeight, amount: 5, fee: fee, isPending: true, isFailed: false, timestamp: 1_700_000_000, note: nil, recipientAddress: "address", accountIndex: 2)
    }

    // These columns have TEXT affinity, so SQLite stores the numbers as text.
    func testBalanceAndBlockHeights() throws {
        XCTAssertNil(try storage.getBalance())
        XCTAssertNil(try storage.getBlockHeights())

        try storage.update(balance: Balance(all: 1_234_567_890_123, unlocked: 42))
        try storage.update(blockHeights: BlockHeights(daemonHeight: 3_500_000, walletHeight: 3_400_000))

        let balance = try XCTUnwrap(storage.getBalance())
        XCTAssertEqual(balance.all, 1_234_567_890_123)
        XCTAssertEqual(balance.unlocked, 42)

        let blockHeights = try XCTUnwrap(storage.getBlockHeights())
        XCTAssertEqual(blockHeights.daemonHeight, 3_500_000)
        XCTAssertEqual(blockHeights.walletHeight, 3_400_000)
    }

    func testTransaction() throws {
        try storage.update(transactions: [transaction(blockHeight: 10, fee: 20)])

        let stored = try XCTUnwrap(storage.transaction(byHash: "hash"))
        XCTAssertEqual(stored.type, .incoming)
        XCTAssertEqual(stored.blockHeight, 10)
        XCTAssertEqual(stored.amount, 5)
        XCTAssertEqual(stored.fee, 20)
        XCTAssertTrue(stored.isPending)
        XCTAssertFalse(stored.isFailed)
        XCTAssertEqual(stored.timestamp, 1_700_000_000)
        XCTAssertNil(stored.note)
        XCTAssertEqual(stored.recipientAddress, "address")
        XCTAssertEqual(stored.accountIndex, 2)
    }

    // A transfer to self is one row, listed under both filters.
    func testSentToSelfIsListedAsIncomingAndOutgoing() throws {
        func make(_ hash: String, _ type: TransactionType, amount: Int64, timestamp: Int) -> Transaction {
            Transaction(hash: hash, type: type, blockHeight: 10, amount: amount, fee: 20, isPending: false, isFailed: false, timestamp: timestamp, note: nil, recipientAddress: "address", accountIndex: 2)
        }
        try storage.update(transactions: [
            make("in", .incoming, amount: 5, timestamp: 3),
            make("self", .sentToSelf, amount: 700, timestamp: 2),
            make("out", .outgoing, amount: 9, timestamp: 1),
        ])

        func hashes(_ type: TransactionFilterType?) throws -> [String] {
            try storage.transactions(fromTimestamp: nil, descending: true, type: type, limit: nil, accountIndex: 2).map(\.hash)
        }
        XCTAssertEqual(try hashes(nil), ["in", "self", "out"])
        XCTAssertEqual(try hashes(.incoming), ["in", "self"])
        XCTAssertEqual(try hashes(.outgoing), ["self", "out"])

        let stored = try XCTUnwrap(storage.transaction(byHash: "self"))
        XCTAssertEqual(stored.type, .sentToSelf)
        XCTAssertEqual(stored.amount, 700)
        XCTAssertEqual(stored.fee, 20)
        XCTAssertEqual(stored.recipientAddress, "address")
        XCTAssertEqual(TransactionInfo(transaction: stored).type, .sentToSelf)

        // Only the transfers to self with a known amount, of all accounts.
        XCTAssertEqual(try storage.selfSendTransactions().map(\.hash), ["self"])
        try storage.update(transactions: [make("self", .sentToSelf, amount: 0, timestamp: 2), make("out", .outgoing, amount: 9, timestamp: 1)])
        XCTAssertTrue(try storage.selfSendTransactions().isEmpty)
    }

    func testValuesAboveInt64MaxAreClamped() throws {
        try storage.update(transactions: [transaction(blockHeight: .max, fee: .max)])
        try storage.update(balance: Balance(all: .max, unlocked: .max))

        let stored = try XCTUnwrap(storage.transaction(byHash: "hash"))
        XCTAssertEqual(stored.blockHeight, UInt64(Int64.max))
        XCTAssertEqual(stored.fee, UInt64(Int64.max))
        XCTAssertEqual(try storage.getBalance()?.all, .max)
    }

    func testCorruptRowsThrow() throws {
        try storage.update(transactions: [transaction(blockHeight: 10, fee: 20)])
        try storage.update(balance: Balance(all: 1, unlocked: 1))
        try storage.dbPool.write { db in
            try db.execute(sql: "UPDATE transactions SET type = 99")
            try db.execute(sql: "UPDATE Balance SET unlocked = 'x'")
        }

        XCTAssertThrowsError(try storage.transaction(byHash: "hash"))
        XCTAssertThrowsError(try storage.getBalance())
    }
}
