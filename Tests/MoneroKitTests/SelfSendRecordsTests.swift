@testable import MoneroKit
import XCTest

/// The steps around OutgoingTransaction.resolve: attaching the outputs (SelfSendOutputs) and
/// mapping the history entries to records (TransactionRecords).
final class SelfSendRecordsTests: XCTestCase {
    private typealias Entry = MoneroCore.Transaction
    private typealias Output = MoneroCore.Transaction.Output
    private typealias Coin = SelfSendOutputs.Coin

    private struct ReadError: Error {}

    private func entry(
        _ hash: String = "hash", direction: Entry.Direction = .out, amount: Int64 = 0, account: UInt32 = 0, blockHeight: UInt64 = 100,
        confirmations: UInt64 = 10, isPending: Bool = false, isFailed: Bool = false, subaddrIndices: [Int] = [],
        transfers: [Entry.Transfer] = [], ownOutputs: [Output] = []
    ) -> Entry {
        Entry(
            direction: direction, isPending: isPending, isFailed: isFailed, amount: amount, fee: 30, subaddrIndices: subaddrIndices,
            subaddrAccount: account, blockHeight: blockHeight, confirmations: confirmations, hash: hash, timestamp: 1_700_000_000,
            note: nil, transfers: transfers, ownOutputs: ownOutputs
        )
    }

    private func coin(_ hash: String = "hash", account: UInt32 = 0, index: UInt32, amount: UInt64) -> Coin {
        Coin(txHash: hash, accountIndex: account, output: Output(subaddressIndex: index, amount: amount))
    }

    // MARK: - SelfSendOutputs

    func testOnlyMinedSelfSendsWithoutTransfersNeedOutputs() {
        XCTAssertTrue(SelfSendOutputs.needsOutputs(entry()))
        XCTAssertFalse(SelfSendOutputs.needsOutputs(entry(transfers: [Entry.Transfer(amount: 1, address: "a")])))
        XCTAssertFalse(SelfSendOutputs.needsOutputs(entry(amount: 1)))
        XCTAssertFalse(SelfSendOutputs.needsOutputs(entry(isPending: true)))
        XCTAssertFalse(SelfSendOutputs.needsOutputs(entry(isFailed: true)))
        XCTAssertFalse(SelfSendOutputs.needsOutputs(entry(direction: .in)))
    }

    func testOutputsAreNotReadWhenNothingNeedsThem() {
        var entries = [entry(amount: 5), entry("in", direction: .in)]
        var cache: [String: [Output]] = [:]

        let error = SelfSendOutputs.attach(to: &entries, cache: &cache) { _ in
            XCTFail("Must not read")
            return []
        }

        XCTAssertNil(error)
        XCTAssertTrue(entries.allSatisfy(\.ownOutputs.isEmpty))
        XCTAssertTrue(cache.isEmpty)
    }

    // The same transaction spends from two accounts' points of view: each entry gets the outputs
    // of its own account only, and outputs of other transactions are left out.
    func testTwoAccountsSharingAHash() {
        var entries = [entry(account: 0), entry(account: 1), entry("other", amount: 5)]
        var cache: [String: [Output]] = [:]
        var requested: Set<String> = []

        SelfSendOutputs.attach(to: &entries, cache: &cache) { hashes in
            requested = hashes
            return [
                self.coin(account: 0, index: 0, amount: 4000),
                self.coin(account: 1, index: 3, amount: 700),
                self.coin(account: 0, index: 2, amount: 100),
                self.coin("unrelated", account: 0, index: 5, amount: 9),
            ]
        }

        XCTAssertEqual(requested, ["hash"])
        XCTAssertEqual(entries[0].ownOutputs, [Output(subaddressIndex: 0, amount: 4000), Output(subaddressIndex: 2, amount: 100)])
        XCTAssertEqual(entries[1].ownOutputs, [Output(subaddressIndex: 3, amount: 700)])
        XCTAssertTrue(entries[2].ownOutputs.isEmpty)
        XCTAssertEqual(cache.count, 2)
    }

    func testCachedOutputsAreNotReadAgain() {
        var cache: [String: [Output]] = [:]
        var reads = 0
        let read: (Set<String>) -> [Coin] = { _ in
            reads += 1
            return [self.coin(index: 2, amount: 700)]
        }

        for _ in 0 ..< 2 {
            var entries = [entry()]
            SelfSendOutputs.attach(to: &entries, cache: &cache, read: read)
            XCTAssertEqual(entries[0].ownOutputs, [Output(subaddressIndex: 2, amount: 700)])
        }

        XCTAssertEqual(reads, 1)
    }

    func testFailedReadIsNotCached() {
        var cache: [String: [Output]] = [:]
        var entries = [entry()]

        let error = SelfSendOutputs.attach(to: &entries, cache: &cache) { _ in throw ReadError() }

        XCTAssertTrue(error is ReadError)
        XCTAssertTrue(entries[0].ownOutputs.isEmpty)
        XCTAssertTrue(cache.isEmpty)

        // The next refresh reads again.
        XCTAssertNil(SelfSendOutputs.attach(to: &entries, cache: &cache) { _ in [self.coin(index: 2, amount: 700)] })
        XCTAssertEqual(entries[0].ownOutputs, [Output(subaddressIndex: 2, amount: 700)])
        XCTAssertEqual(cache.count, 1)
    }

    // A failed read does not take away what is cached for other entries.
    func testFailedReadKeepsCachedEntries() {
        var cache: [String: [Output]] = [:]
        var entries = [entry("a")]
        SelfSendOutputs.attach(to: &entries, cache: &cache) { _ in [self.coin("a", index: 2, amount: 700)] }

        entries = [entry("a"), entry("b")]
        XCTAssertNotNil(SelfSendOutputs.attach(to: &entries, cache: &cache) { _ in throw ReadError() })

        XCTAssertEqual(entries[0].ownOutputs, [Output(subaddressIndex: 2, amount: 700)])
        XCTAssertTrue(entries[1].ownOutputs.isEmpty)
    }

    func testEmptyOutputsAreNotCached() {
        var cache: [String: [Output]] = [:]
        var entries = [entry()]
        var reads = 0

        for _ in 0 ..< 2 {
            SelfSendOutputs.attach(to: &entries, cache: &cache) { _ in
                reads += 1
                return []
            }
        }

        XCTAssertTrue(cache.isEmpty)
        XCTAssertEqual(reads, 2)
    }

    // Until the transaction is final its outputs are attached but read again on each refresh.
    func testOutputsAreCachedOnlyAfterTheConfirmationsThreshold() {
        var cache: [String: [Output]] = [:]
        var reads = 0
        let read: (Set<String>) -> [Coin] = { _ in
            reads += 1
            return [self.coin(index: 2, amount: 700)]
        }

        for confirmations in [0, 1, Kit.confirmationsThreshold - 1] {
            var entries = [entry(confirmations: confirmations)]
            SelfSendOutputs.attach(to: &entries, cache: &cache, read: read)
            XCTAssertEqual(entries[0].ownOutputs, [Output(subaddressIndex: 2, amount: 700)])
            XCTAssertTrue(cache.isEmpty)
        }
        XCTAssertEqual(reads, 3)

        for _ in 0 ..< 2 {
            var entries = [entry(confirmations: Kit.confirmationsThreshold)]
            SelfSendOutputs.attach(to: &entries, cache: &cache, read: read)
        }
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(cache.count, 1)
    }

    func testTransactionMinedAtAnotherHeightIsReadAgain() {
        var cache: [String: [Output]] = [:]
        var entries = [entry(blockHeight: 100)]
        SelfSendOutputs.attach(to: &entries, cache: &cache) { _ in [self.coin(index: 2, amount: 700)] }

        entries = [entry(blockHeight: 101)]
        SelfSendOutputs.attach(to: &entries, cache: &cache) { _ in [self.coin(index: 2, amount: 800)] }

        XCTAssertEqual(entries[0].ownOutputs, [Output(subaddressIndex: 2, amount: 800)])
    }

    // MARK: - TransactionRecords

    private let addresses: [Int: [Int: String]] = [0: [0: "primary0", 1: "sub0-1", 2: "sub0-2"], 1: [0: "primary1", 3: "sub1-3"]]

    private func records(_ entries: [Entry], stored: [Transaction] = []) -> [Transaction] {
        TransactionRecords.make(
            from: entries,
            addresses: { account in
                (self.addresses[account] ?? [:]).map { SubAddress(address: $0.value, index: $0.key, transactionsCount: 0, accountIndex: account) }
            },
            stored: stored
        )
    }

    private func stored(_ hash: String = "hash", type: TransactionType = .sentToSelf, amount: Int64, account: Int = 0, recipientAddress: String? = "sub0-2") -> Transaction {
        Transaction(hash: hash, type: type, blockHeight: 90, amount: amount, fee: 30, isPending: false, isFailed: false, timestamp: 1, note: nil, recipientAddress: recipientAddress, accountIndex: account)
    }

    func testIncomingAndOutgoingEntriesAreMappedAsBefore() {
        let result = records([
            entry("in", direction: .in, amount: 5, account: 1, subaddrIndices: [3]),
            entry("out", amount: 9, transfers: [Entry.Transfer(amount: 9, address: "foreign")]),
        ])

        XCTAssertEqual(result.map(\.hash), ["in", "out"])
        XCTAssertEqual(result.map(\.type), [.incoming, .outgoing])
        XCTAssertEqual(result.map(\.amount), [5, 9])
        XCTAssertEqual(result.map(\.recipientAddress), ["sub1-3", nil])
        XCTAssertEqual(result.map(\.accountIndex), [1, 0])
        XCTAssertEqual(result[1].fee, 30)
        XCTAssertEqual(result[1].blockHeight, 100)
    }

    func testSelfSendWithTransfers() {
        let record = records([entry(transfers: [Entry.Transfer(amount: 700, address: "sub0-1")])])[0]

        XCTAssertEqual(record.type, .sentToSelf)
        XCTAssertEqual(record.amount, 700)
        XCTAssertEqual(record.recipientAddress, "sub0-1")
        XCTAssertEqual(record.fee, 30)
    }

    // The addresses of the entry's own account decide; another account's address is a payment.
    func testPendingTransferIsJudgedByTheAddressesOfItsAccount() {
        let toOwn = entry(amount: 700, isPending: true, transfers: [Entry.Transfer(amount: 700, address: "sub0-2")])
        let toOtherAccount = entry(amount: 700, isPending: true, transfers: [Entry.Transfer(amount: 700, address: "sub1-3")])
        let fromOtherAccount = entry(amount: 700, account: 1, isPending: true, transfers: [Entry.Transfer(amount: 700, address: "sub1-3")])

        XCTAssertEqual(records([toOwn, toOtherAccount, fromOtherAccount]).map(\.type), [.sentToSelf, .outgoing, .sentToSelf])
    }

    func testTwoAccountsSharingAHashUseTheirOwnOutputsAndAddresses() {
        let result = records([
            entry(account: 0, ownOutputs: [Output(subaddressIndex: 0, amount: 4000), Output(subaddressIndex: 2, amount: 100)]),
            entry(account: 1, ownOutputs: [Output(subaddressIndex: 3, amount: 700)]),
        ])

        XCTAssertEqual(result.map(\.type), [.sentToSelf, .sentToSelf])
        XCTAssertEqual(result.map(\.amount), [100, 700])
        XCTAssertEqual(result.map(\.recipientAddress), ["sub0-2", "sub1-3"])
        XCTAssertEqual(result.map(\.accountIndex), [0, 1])
    }

    // After a reorg the destinations are gone, and two outputs on subaddress 0 cannot be told apart.
    func testUnknownAmountKeepsTheStoredOne() {
        let ambiguous = entry(ownOutputs: [Output(subaddressIndex: 0, amount: 4000), Output(subaddressIndex: 0, amount: 700)])
        let record = records([ambiguous], stored: [stored(amount: 700, recipientAddress: "primary0")])[0]

        XCTAssertEqual(record.type, .sentToSelf)
        XCTAssertEqual(record.amount, 700)
        XCTAssertEqual(record.recipientAddress, "primary0")
        XCTAssertEqual(record.blockHeight, 100) // everything else is the new entry's
    }

    // The outputs could not be read after a relaunch.
    func testFailedReadKeepsTheStoredAmount() {
        XCTAssertEqual(records([entry()], stored: [stored(amount: 700)])[0].amount, 700)
        XCTAssertEqual(records([entry(isPending: true)], stored: [stored(amount: 700)])[0].amount, 700)
    }

    func testKnownAmountWinsOverTheStoredOne() {
        let record = records([entry(ownOutputs: [Output(subaddressIndex: 1, amount: 900)])], stored: [stored(amount: 700)])[0]

        XCTAssertEqual(record.amount, 900)
        XCTAssertEqual(record.recipientAddress, "sub0-1")
    }

    func testStoredAmountIsKeptOnlyForTheSameTransactionAndAccount() {
        XCTAssertEqual(records([entry()], stored: [stored("other", amount: 700)])[0].amount, 0)
        XCTAssertEqual(records([entry()], stored: [stored(amount: 700, account: 1)])[0].amount, 0)
        XCTAssertEqual(records([entry(account: 1)], stored: [stored(amount: 700, account: 1)])[0].amount, 700)
    }

    func testStoredRowsOfOtherTypesOrWithoutAmountAreNotUsed() {
        XCTAssertEqual(records([entry()], stored: [stored(type: .outgoing, amount: 700)])[0].amount, 0)
        XCTAssertEqual(records([entry()], stored: [stored(type: .incoming, amount: 700)])[0].amount, 0)
        XCTAssertNil(records([entry()], stored: [stored(amount: 0)])[0].recipientAddress)
    }

    // A payment is never touched by a stored self-send row.
    func testOutgoingEntryIgnoresTheStoredAmount() {
        let record = records([entry(amount: 5)], stored: [stored(amount: 700)])[0]

        XCTAssertEqual(record.type, .outgoing)
        XCTAssertEqual(record.amount, 5)
        XCTAssertNil(record.recipientAddress)
    }
}
