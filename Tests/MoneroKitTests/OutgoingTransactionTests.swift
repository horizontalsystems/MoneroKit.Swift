@testable import MoneroKit
import XCTest

final class OutgoingTransactionTests: XCTestCase {
    private typealias Transfer = MoneroCore.Transaction.Transfer
    private typealias Output = MoneroCore.Transaction.Output

    // Addresses of the spending account by subaddress index.
    private let own = [0: "primary", 1: "sub1", 2: "sub2"]

    private func resolve(amount: Int64, isPending: Bool = false, transfers: [Transfer] = [], ownOutputs: [Output] = []) -> OutgoingTransaction.Resolved {
        OutgoingTransaction.resolve(
            amount: amount,
            isPending: isPending,
            transfers: transfers,
            ownOutputs: ownOutputs,
            isOwnAddress: { self.own.values.contains($0) },
            ownAddress: { self.own[$0] }
        )
    }

    private func assert(_ resolved: OutgoingTransaction.Resolved, _ type: TransactionType, _ amount: Int64, _ recipientAddress: String?, line: UInt = #line) {
        XCTAssertEqual(resolved, OutgoingTransaction.Resolved(type: type, amount: amount, recipientAddress: recipientAddress), line: line)
    }

    // MARK: - Sent by this wallet (transfers are known)

    func testConfirmedSelfSendTakesAmountAndAddressFromTransfers() {
        assert(resolve(amount: 0, transfers: [Transfer(amount: 700, address: "sub1")]), .sentToSelf, 700, "sub1")
    }

    func testConfirmedSelfSendSumsTransfers() {
        let transfers = [Transfer(amount: 700, address: "sub1"), Transfer(amount: 300, address: "primary")]
        assert(resolve(amount: 0, transfers: transfers), .sentToSelf, 1000, "sub1")
    }

    // The outputs are not used when the transfers are known.
    func testTransfersWinOverOutputs() {
        let resolved = resolve(amount: 0, transfers: [Transfer(amount: 700, address: "sub1")], ownOutputs: [Output(subaddressIndex: 2, amount: 5)])
        assert(resolved, .sentToSelf, 700, "sub1")
    }

    // Mined, and the destination is not in the known addresses (e.g. an integrated address).
    func testConfirmedSelfSendToUnknownOwnAddress() {
        assert(resolve(amount: 0, transfers: [Transfer(amount: 700, address: "integrated")]), .sentToSelf, 700, "integrated")
    }

    func testPendingToOwnSubaddress() {
        assert(resolve(amount: 700, isPending: true, transfers: [Transfer(amount: 700, address: "sub2")]), .sentToSelf, 700, "sub2")
    }

    // Seen in the pool by a wallet that did not send it: no destinations and nothing mined yet.
    func testPendingSelfSendWithoutTransfersHasNoAmount() {
        assert(resolve(amount: 0, isPending: true), .sentToSelf, 0, nil)
    }

    func testPendingToForeignAddress() {
        assert(resolve(amount: 700, isPending: true, transfers: [Transfer(amount: 700, address: "foreign")]), .outgoing, 700, nil)
    }

    func testMixedDestinationsStayOutgoing() {
        let transfers = [Transfer(amount: 700, address: "sub1"), Transfer(amount: 300, address: "foreign")]
        assert(resolve(amount: 1000, isPending: true, transfers: transfers), .outgoing, 1000, nil)
        assert(resolve(amount: 1000, transfers: transfers), .outgoing, 1000, nil)
    }

    func testNormalOutgoingIsUnchanged() {
        assert(resolve(amount: 500, transfers: [Transfer(amount: 500, address: "foreign")]), .outgoing, 500, nil)
    }

    // Only a pending entry is judged by its destinations: a mined self-send always has amount 0.
    func testConfirmedNonZeroAmountStaysOutgoing() {
        assert(resolve(amount: 700, transfers: [Transfer(amount: 700, address: "sub1")]), .outgoing, 700, nil)
    }

    func testTransfersSumIsClamped() {
        let transfers = [Transfer(amount: .max, address: "sub1"), Transfer(amount: 1, address: "sub1")]
        assert(resolve(amount: 0, transfers: transfers), .sentToSelf, .max, "sub1")
    }

    // MARK: - Restored wallet (no transfers)

    func testNormalOutgoingWithoutTransfersIsUnchanged() {
        // Outputs are never attached to such an entry; even if they were, they are not used.
        assert(resolve(amount: 500, ownOutputs: [Output(subaddressIndex: 1, amount: 9)]), .outgoing, 500, nil)
    }

    func testSelfSendWithoutTransfersAndOutputsHasNoAmount() {
        assert(resolve(amount: 0), .sentToSelf, 0, nil)
    }

    func testSelfSendToSubaddressIsRecoveredFromOutputs() {
        let outputs = [Output(subaddressIndex: 0, amount: 4000), Output(subaddressIndex: 2, amount: 700)]
        assert(resolve(amount: 0, ownOutputs: outputs), .sentToSelf, 700, "sub2")
    }

    func testSelfSendToUnknownSubaddressHasAmountButNoAddress() {
        let outputs = [Output(subaddressIndex: 0, amount: 4000), Output(subaddressIndex: 9, amount: 700)]
        assert(resolve(amount: 0, ownOutputs: outputs), .sentToSelf, 700, nil)
    }

    // The recipient is the lowest subaddress that was paid.
    func testSelfSendToSeveralSubaddressesIsSummed() {
        let outputs = [Output(subaddressIndex: 2, amount: 700), Output(subaddressIndex: 0, amount: 4000), Output(subaddressIndex: 1, amount: 100), Output(subaddressIndex: 2, amount: 50)]
        assert(resolve(amount: 0, ownOutputs: outputs), .sentToSelf, 850, "sub1")
    }

    // Everything was sent: no change output exists.
    func testSelfSendWithoutChange() {
        assert(resolve(amount: 0, ownOutputs: [Output(subaddressIndex: 0, amount: 4700)]), .sentToSelf, 4700, "primary")
        assert(resolve(amount: 0, ownOutputs: [Output(subaddressIndex: 1, amount: 4700)]), .sentToSelf, 4700, "sub1")
        assert(resolve(amount: 0, ownOutputs: [Output(subaddressIndex: 1, amount: 4000), Output(subaddressIndex: 2, amount: 700)]), .sentToSelf, 4700, "sub1")
    }

    // Sent to subaddress 0, where the change goes too: the two cannot be told apart.
    func testSelfSendToPrimaryAddressWithChangeHasNoAmount() {
        let outputs = [Output(subaddressIndex: 0, amount: 4000), Output(subaddressIndex: 0, amount: 700)]
        assert(resolve(amount: 0, ownOutputs: outputs), .sentToSelf, 0, nil)
    }

    // Sent to the primary address and a subaddress, with change: reporting only the subaddress
    // part would understate the amount.
    func testSelfSendToPrimaryAndSubaddressWithChangeHasNoAmount() {
        let outputs = [Output(subaddressIndex: 0, amount: 1000), Output(subaddressIndex: 3, amount: 2000), Output(subaddressIndex: 0, amount: 700)]
        assert(resolve(amount: 0, ownOutputs: outputs), .sentToSelf, 0, nil)
    }

    func testZeroAmountOutputsAreIgnored() {
        assert(resolve(amount: 0, ownOutputs: [Output(subaddressIndex: 0, amount: 0), Output(subaddressIndex: 2, amount: 700)]), .sentToSelf, 700, "sub2")
        assert(resolve(amount: 0, ownOutputs: [Output(subaddressIndex: 0, amount: 900), Output(subaddressIndex: 0, amount: 0)]), .sentToSelf, 900, "primary")
        assert(resolve(amount: 0, ownOutputs: [Output(subaddressIndex: 0, amount: 900), Output(subaddressIndex: 4, amount: 0)]), .sentToSelf, 900, "primary")
    }

    // MARK: - sentOutputs (the cases of monero-kit-android's SelfSendRecoveryTest)

    func testSentOutputs() {
        func out(_ index: UInt32, _ amount: UInt64) -> Output { Output(subaddressIndex: index, amount: amount) }

        XCTAssertEqual(OutgoingTransaction.sentOutputs([out(0, 700), out(3, 1000)]), [out(3, 1000)])
        XCTAssertEqual(OutgoingTransaction.sentOutputs([out(2, 500)]), [out(2, 500)])
        XCTAssertEqual(OutgoingTransaction.sentOutputs([out(5, 200), out(0, 100), out(2, 300), out(5, 400)]), [out(5, 200), out(2, 300), out(5, 400)])
        XCTAssertEqual(OutgoingTransaction.sentOutputs([out(0, 900)]), [out(0, 900)])
        XCTAssertNil(OutgoingTransaction.sentOutputs([out(0, 1000), out(0, 700)]))
        XCTAssertNil(OutgoingTransaction.sentOutputs([out(0, 1000), out(3, 2000), out(0, 700)]))
        XCTAssertNil(OutgoingTransaction.sentOutputs([]))
        XCTAssertEqual(OutgoingTransaction.sentOutputs([out(0, 900), out(0, 0)]), [out(0, 900)])
        XCTAssertEqual(OutgoingTransaction.sentOutputs([out(0, 900), out(4, 0)]), [out(0, 900)])
    }
}
