@testable import MoneroKit
import XCTest

final class PreparedSendSlotTests: XCTestCase {
    private typealias Slot = PreparedSendSlot<String>

    private func assertCommitThrows(_ slot: Slot, _ id: UUID, _ expected: PreparedSendError, line: UInt = #line) {
        XCTAssertThrowsError(try slot.startCommit(id: id), line: line) { error in
            XCTAssertEqual(error as? PreparedSendError, expected, line: line)
        }
    }

    private func broadcastPayload(_ slot: Slot, _ id: UUID, line: UInt = #line) -> (payload: String, isRetry: Bool)? {
        guard case let .broadcast(payload, isRetry)? = try? slot.startCommit(id: id) else {
            XCTFail("Not ready for a broadcast", line: line)
            return nil
        }
        return (payload, isRetry)
    }

    func testStartCommitLeavesTheTransactionInTheSlot() {
        var slot = Slot()
        let id = UUID()
        XCTAssertNil(slot.put(id: id, payload: "a"))

        XCTAssertEqual(broadcastPayload(slot, id)?.payload, "a")
        XCTAssertEqual(broadcastPayload(slot, id)?.isRetry, false)
        XCTAssertEqual(slot.current?.id, id)
    }

    func testSentIsRememberedAndAnsweredAgainWithoutABroadcast() {
        var slot = Slot()
        let id = UUID()
        _ = slot.put(id: id, payload: "a")

        XCTAssertEqual(slot.finishSent(id: id, txHashes: ["h1", "h2"]), "a")
        XCTAssertNil(slot.current)

        // A second commit (a double slide) gets the hashes, never an error that reads as
        // "nothing was sent", and nothing to broadcast or free.
        guard case let .alreadySent(txHashes)? = try? slot.startCommit(id: id) else { return XCTFail("Expected alreadySent") }
        XCTAssertEqual(txHashes, ["h1", "h2"])
        XCTAssertNil(slot.finishSent(id: id, txHashes: ["h1", "h2"]))
        XCTAssertNil(slot.discard(id: id))
        XCTAssertNil(slot.supersede())
        XCTAssertNil(slot.close())
        XCTAssertEqual(slot.outcome(of: id), .sent(txHashes: ["h1", "h2"]))
    }

    func testSentStaysSentAfterLaterPreparesAndTheCloseOfTheWallet() {
        var slot = Slot()
        let id = UUID()
        _ = slot.put(id: id, payload: "a")
        _ = slot.finishSent(id: id, txHashes: ["h"])

        _ = slot.put(id: UUID(), payload: "b")
        _ = slot.close()
        XCTAssertEqual(slot.outcome(of: id), .sent(txHashes: ["h"]))
    }

    func testUnclearCommitKeepsTheTransactionForARebroadcast() {
        var slot = Slot()
        let id = UUID()
        _ = slot.put(id: id, payload: "a")

        slot.markUnclear(id: id)
        let retry = broadcastPayload(slot, id)
        XCTAssertEqual(retry?.payload, "a")
        XCTAssertEqual(retry?.isRetry, true)

        // The rebroadcast settles it.
        XCTAssertEqual(slot.finishSent(id: id, txHashes: ["h"]), "a")
        XCTAssertEqual(slot.outcome(of: id), .sent(txHashes: ["h"]))
    }

    func testUnclearThenEndedIsNeverReportedAsNothingSent() {
        let enders: [(inout Slot, UUID) -> String?] = [
            { slot, _ in slot.supersede() },
            { slot, _ in slot.put(id: UUID(), payload: "b") },
            { slot, id in slot.discard(id: id) },
            { slot, _ in slot.close() },
        ]

        for end in enders {
            var slot = Slot()
            let id = UUID()
            _ = slot.put(id: id, payload: "a")
            slot.markUnclear(id: id)

            XCTAssertEqual(end(&slot, id), "a")
            XCTAssertEqual(slot.outcome(of: id), .notSent(.outcomeUnknown))
            XCTAssertFalse(PreparedSendError.outcomeUnknown.nothingWasSent)
        }
    }

    func testRefusalAfterAnUnclearCommitKeepsItsReason() {
        var slot = Slot()
        let id = UUID()
        _ = slot.put(id: id, payload: "a")
        slot.markUnclear(id: id)

        XCTAssertEqual(slot.finishNotSent(id: id, reason: .inputsAlreadySpent), "a")
        assertCommitThrows(slot, id, .inputsAlreadySpent)
    }

    func testMarkUnclearOfAnotherHandleChangesNothing() {
        var slot = Slot()
        let id = UUID()
        _ = slot.put(id: id, payload: "a")

        slot.markUnclear(id: UUID())
        XCTAssertEqual(broadcastPayload(slot, id)?.isRetry, false)
        XCTAssertEqual(slot.discard(id: id), "a")
        XCTAssertEqual(slot.outcome(of: id), .notSent(.discarded))
    }

    func testFinishNotSentFreesOnceAndRemembersTheReason() {
        var slot = Slot()
        let id = UUID()
        _ = slot.put(id: id, payload: "a")

        XCTAssertEqual(slot.finishNotSent(id: id, reason: .expired), "a")
        XCTAssertNil(slot.finishNotSent(id: id, reason: .fundsChanged))
        assertCommitThrows(slot, id, .expired)
    }

    func testPutReturnsTheReplacedPayloadAndEndsIt() {
        var slot = Slot()
        let first = UUID()
        let second = UUID()

        XCTAssertNil(slot.put(id: first, payload: "a"))
        XCTAssertEqual(slot.put(id: second, payload: "b"), "a")

        assertCommitThrows(slot, first, .superseded)
        XCTAssertEqual(broadcastPayload(slot, second)?.payload, "b")
        // Finishing the old one does not touch the new one.
        XCTAssertNil(slot.finishSent(id: first, txHashes: ["h"]))
        XCTAssertNil(slot.finishNotSent(id: first, reason: .expired))
        XCTAssertEqual(slot.current?.id, second)
        XCTAssertEqual(slot.outcome(of: first), .notSent(.superseded))
    }

    func testSupersedeBeforeABuildEndsThePreparedOne() {
        var slot = Slot()
        let id = UUID()
        _ = slot.put(id: id, payload: "a")

        XCTAssertEqual(slot.supersede(), "a")
        XCTAssertNil(slot.supersede())
        assertCommitThrows(slot, id, .superseded)
    }

    func testDiscardReturnsThePayloadOnce() {
        var slot = Slot()
        let id = UUID()
        _ = slot.put(id: id, payload: "a")

        XCTAssertEqual(slot.discard(id: id), "a")
        XCTAssertNil(slot.discard(id: id))
        assertCommitThrows(slot, id, .discarded)
    }

    func testDiscardOfAnOldHandleLeavesTheCurrentOne() {
        var slot = Slot()
        let first = UUID()
        let second = UUID()
        _ = slot.put(id: first, payload: "a")
        _ = slot.put(id: second, payload: "b")

        XCTAssertNil(slot.discard(id: first))
        XCTAssertEqual(slot.outcome(of: first), .notSent(.superseded))
        XCTAssertEqual(broadcastPayload(slot, second)?.payload, "b")
    }

    func testCloseReturnsThePayloadOnceAndEndsIt() {
        var slot = Slot()
        let id = UUID()
        _ = slot.put(id: id, payload: "a")

        XCTAssertEqual(slot.close(), "a")
        XCTAssertNil(slot.close())
        assertCommitThrows(slot, id, .walletClosed)
    }

    func testUnknownHandleIsNotReportedAsNothingSent() {
        var slot = Slot()
        assertCommitThrows(slot, UUID(), .outcomeUnknown)

        _ = slot.put(id: UUID(), payload: "a")
        assertCommitThrows(slot, UUID(), .outcomeUnknown)
        XCTAssertNotNil(slot.current)
    }

    func testOnlyTheLastOutcomesAreRemembered() {
        var slot = Slot()
        let sent = UUID()
        _ = slot.put(id: sent, payload: "s")
        _ = slot.finishSent(id: sent, txHashes: ["h"])

        let ids = (0 ..< Slot.endedLimit).map { _ in UUID() }
        for id in ids.dropLast() {
            _ = slot.put(id: id, payload: "x")
        }
        _ = slot.supersede()
        XCTAssertEqual(slot.outcome(of: sent), .sent(txHashes: ["h"]))

        // One more pushes the sent one out: it then reads as unknown, not as never sent.
        _ = slot.put(id: ids[ids.count - 1], payload: "x")
        _ = slot.close()
        XCTAssertEqual(slot.outcome(of: sent), .notSent(.outcomeUnknown))
        XCTAssertEqual(slot.outcome(of: ids[0]), .notSent(.superseded))
        XCTAssertEqual(slot.outcome(of: ids[ids.count - 1]), .notSent(.walletClosed))
    }

    func testEveryPayloadIsHandedOutExactlyOnce() {
        var slot = Slot()
        var freed: [String] = []
        var ended: [UUID] = []

        for i in 0 ..< 18 {
            let id = UUID()
            if let replaced = slot.put(id: id, payload: "p\(i)") { freed.append(replaced) }
            if i % 2 == 0 { slot.markUnclear(id: id) }

            switch i % 6 {
            case 0: if let payload = slot.finishSent(id: id, txHashes: ["h\(i)"]) { freed.append(payload) }
            case 1: if let payload = slot.finishNotSent(id: id, reason: .rejectedByNode) { freed.append(payload) }
            case 2: if let payload = slot.discard(id: id) { freed.append(payload) }
            case 3: if let payload = slot.close() { freed.append(payload) }
            case 4: if let payload = slot.supersede() { freed.append(payload) }
            default: () // stays prepared: replaced by the next put
            }

            // Handles that have ended give nothing to broadcast or free again, on any path.
            for old in ended {
                if case .broadcast? = try? slot.startCommit(id: old) { XCTFail("An ended handle is ready for a broadcast") }
                XCTAssertNil(slot.discard(id: old))
                XCTAssertNil(slot.finishSent(id: old, txHashes: []))
                XCTAssertNil(slot.finishNotSent(id: old, reason: .expired))
            }
            ended.append(id)
        }
        if let payload = slot.close() { freed.append(payload) }

        XCTAssertEqual(freed.count, 18)
        XCTAssertEqual(Set(freed), Set((0 ..< 18).map { "p\($0)" }))
    }
}

final class PreparedSendErrorTests: XCTestCase {
    func testWhichErrorsSayThatNothingWasSent() {
        let certain: [PreparedSendError] = [.superseded, .discarded, .walletClosed, .expired, .fundsChanged, .chainReorganized, .nodeUnreachable]
        let uncertain: [PreparedSendError] = [.inputsAlreadySpent, .rejectedByNode, .outcomeUnknown]

        for error in certain {
            XCTAssertTrue(error.nothingWasSent, "\(error)")
            XCTAssertTrue(error.localizedDescription.contains("Nothing was sent"), "\(error)")
        }
        for error in uncertain {
            XCTAssertFalse(error.nothingWasSent, "\(error)")
            XCTAssertFalse(error.localizedDescription.contains("Nothing was sent"), "\(error)")
            XCTAssertTrue(error.localizedDescription.contains("Check the transaction list"), "\(error)")
        }
    }
}

final class PreparedSendFreshnessTests: XCTestCase {
    private func snapshot(unlocked: UInt64 = 80, height: UInt64 = 1000, time: TimeInterval = 50) -> PreparedSendFreshness.Snapshot {
        .init(unlockedBalance: unlocked, walletHeight: height, time: time)
    }

    func testUnchangedIsFresh() {
        XCTAssertNil(PreparedSendFreshness.staleReason(prepared: snapshot(), current: snapshot()))
    }

    func testNewBlocksAndUnlockedFundsKeepItFresh() {
        XCTAssertNil(PreparedSendFreshness.staleReason(prepared: snapshot(), current: snapshot(unlocked: 90, height: 1003, time: 110)))
    }

    func testAgeLimit() {
        let limit = PreparedSendFreshness.maxAge
        XCTAssertEqual(limit, 600)
        XCTAssertNil(PreparedSendFreshness.staleReason(prepared: snapshot(), current: snapshot(time: 50 + limit)))
        XCTAssertEqual(PreparedSendFreshness.staleReason(prepared: snapshot(), current: snapshot(time: 50 + limit + 0.001)), .expired)
    }

    func testClockThatWentBackIsExpired() {
        XCTAssertEqual(PreparedSendFreshness.staleReason(prepared: snapshot(), current: snapshot(time: 49)), .expired)
    }

    func testLowerUnlockedBalanceMeansFundsChanged() {
        XCTAssertEqual(PreparedSendFreshness.staleReason(prepared: snapshot(), current: snapshot(unlocked: 79)), .fundsChanged)
    }

    func testLowerHeightMeansReorganisation() {
        XCTAssertEqual(PreparedSendFreshness.staleReason(prepared: snapshot(), current: snapshot(height: 999)), .chainReorganized)
        // Reported first: the balance of a wallet that went back is lower for the same reason.
        XCTAssertEqual(PreparedSendFreshness.staleReason(prepared: snapshot(), current: snapshot(unlocked: 1, height: 999, time: 5000)), .chainReorganized)
    }

    func testFundsChangedIsReportedBeforeExpired() {
        XCTAssertEqual(PreparedSendFreshness.staleReason(prepared: snapshot(), current: snapshot(unlocked: 1, time: 5000)), .fundsChanged)
    }

    func testClockIsMonotonic() {
        let first = PreparedSendFreshness.now()
        let second = PreparedSendFreshness.now()
        XCTAssertGreaterThan(first, 0)
        XCTAssertGreaterThanOrEqual(second, first)
        XCTAssertGreaterThanOrEqual(elapsedMilliseconds(since: first), 0)
        XCTAssertEqual(elapsedMilliseconds(since: second + 1000), 0)
    }
}

final class CommitPlanTests: XCTestCase {
    func testOneStepSendGoesStraightToTheBroadcast() {
        // No freshness check: the transaction was built a moment ago, and a balance that moved
        // meanwhile must not fail the send.
        for age in [nil, 0, 45, 5000] as [TimeInterval?] {
            XCTAssertEqual(CommitPlan.make(oneStep: true, isRetry: false, age: age), CommitPlan(checkFreshness: false, checkAlreadyKnown: false, reconnectFirst: false))
        }
    }

    func testFirstCommitChecksFreshnessAndReconnectsOnlyWhenOld() {
        let limit = PreparedSendFreshness.reconnectAge
        XCTAssertEqual(limit, 30)
        XCTAssertEqual(CommitPlan.make(oneStep: false, isRetry: false, age: 3), CommitPlan(checkFreshness: true, checkAlreadyKnown: false, reconnectFirst: false))
        XCTAssertEqual(CommitPlan.make(oneStep: false, isRetry: false, age: limit - 0.001), CommitPlan(checkFreshness: true, checkAlreadyKnown: false, reconnectFirst: false))
        XCTAssertEqual(CommitPlan.make(oneStep: false, isRetry: false, age: limit), CommitPlan(checkFreshness: true, checkAlreadyKnown: false, reconnectFirst: true))
    }

    func testUnknownOrNegativeAgeReconnects() {
        XCTAssertTrue(CommitPlan.make(oneStep: false, isRetry: false, age: nil).reconnectFirst)
        XCTAssertTrue(CommitPlan.make(oneStep: false, isRetry: false, age: -1).reconnectFirst)
    }

    func testRetrySkipsFreshnessAsksTheWalletAndReconnects() {
        // The balance may be lower because the first commit did send it.
        for age in [nil, 1, 5000] as [TimeInterval?] {
            XCTAssertEqual(CommitPlan.make(oneStep: false, isRetry: true, age: age), CommitPlan(checkFreshness: false, checkAlreadyKnown: true, reconnectFirst: true))
        }
    }

    func testFailedReconnectIsNothingSentOnlyOnTheFirstCommit() {
        XCTAssertEqual(CommitPlan.reconnectFailure(isRetry: false) as? PreparedSendError, .nodeUnreachable)

        guard case MoneroCoreError.transactionCommitFailed = CommitPlan.reconnectFailure(isRetry: true) else {
            return XCTFail("A retry that cannot reach the node may have been sent earlier")
        }
    }
}

final class SendPlanTests: XCTestCase {
    func testAllIsASweep() throws {
        let plan = try SendPlan.resolve(amount: .all, selectedSum: nil)
        XCTAssertEqual(plan.nativeAmount, 0)
        XCTAssertTrue(plan.isSweep)

        let selected = try SendPlan.resolve(amount: .all, selectedSum: 700)
        XCTAssertEqual(selected.nativeAmount, 0)
        XCTAssertTrue(selected.isSweep)
    }

    func testValueIsSentAsItIs() throws {
        let plan = try SendPlan.resolve(amount: .value(500), selectedSum: nil)
        XCTAssertEqual(plan.nativeAmount, 500)
        XCTAssertFalse(plan.isSweep)
    }

    func testValueBelowTheSelectionIsNotASweep() throws {
        let plan = try SendPlan.resolve(amount: .value(699), selectedSum: 700)
        XCTAssertEqual(plan.nativeAmount, 699)
        XCTAssertFalse(plan.isSweep)
    }

    func testExactSumOfTheSelectionIsASweep() throws {
        let plan = try SendPlan.resolve(amount: .value(700), selectedSum: 700)
        XCTAssertEqual(plan.nativeAmount, 0)
        XCTAssertTrue(plan.isSweep)
    }

    func testInvalidValueThrows() {
        XCTAssertThrowsError(try SendPlan.resolve(amount: .value(0), selectedSum: nil))
        XCTAssertThrowsError(try SendPlan.resolve(amount: .value(-5), selectedSum: 0))
    }

    func testTotalIsAmountPlusFee() {
        let prepared = PreparedSend(id: UUID(), amount: 900, fee: 100, transactionCount: 1, txHashes: ["a"], isSweep: true)
        XCTAssertEqual(prepared.total, 1000)

        let huge = PreparedSend(id: UUID(), amount: .max, fee: 1, transactionCount: 1, txHashes: ["a"], isSweep: false)
        XCTAssertEqual(huge.total, .max)
    }
}

final class CommitResultTests: XCTestCase {
    private func rejected(_ reason: String?) -> String {
        "transaction <abc> was rejected by daemon with status: Failed" + (reason.map { ". Reason: \($0)" } ?? "")
    }

    private func classify(_ text: String, returned: Bool = false, remaining: Int = 1, total: Int = 1) -> CommitResult {
        CommitResult.classify(commitReturned: returned, errorText: text, remaining: remaining, total: total)
    }

    func testCommitThatReturnedTrueIsSent() {
        XCTAssertEqual(classify("", returned: true, remaining: 0), .sent)
    }

    func testNoneLeftIsSentEvenWhenTheCommitAnswersFalse() {
        // A second commit of the same object answers false for good, with the old message.
        XCTAssertEqual(classify("no connection to daemon. Please make sure daemon is running.", remaining: 0, total: 1), .sent)
        XCTAssertEqual(classify(rejected("double spend"), remaining: 0, total: 3), .sent)
    }

    func testDoubleSpendWithNothingSent() {
        XCTAssertEqual(classify(rejected("double spend")), .inputsSpent)
        XCTAssertEqual(classify(rejected("double spend, invalid input"), remaining: 3, total: 3), .inputsSpent)
    }

    func testValidationRefusalWithNothingSent() {
        for reason in ["fee too low", "invalid input", "bad ring size", "too big", "overspend", "invalid output", "too few outputs"] {
            XCTAssertEqual(classify(rejected(reason)), .rejected, reason)
        }
    }

    func testBusyIsUnclear() {
        // A syncing node with a bootstrap daemon passes the transaction on, then answers busy.
        XCTAssertEqual(classify("daemon is busy. Please try again later."), .unclear)
    }

    func testRefusalsThatDoNotProveAnythingAreUnclear() {
        XCTAssertEqual(classify(rejected("tx sanity check failed")), .unclear)
        XCTAssertEqual(classify(rejected("double spend, tx sanity check failed")), .unclear)
        XCTAssertEqual(classify(rejected("tx was not relayed")), .unclear)
        XCTAssertEqual(classify(rejected(nil)), .unclear)
        XCTAssertEqual(classify(rejected(" ")), .unclear)
    }

    func testRefusalAfterAPartOfASplitSendWentOutIsUnclear() {
        XCTAssertEqual(classify(rejected("double spend"), remaining: 2, total: 3), .unclear)
        XCTAssertEqual(classify(rejected("fee too low"), remaining: 1, total: 2), .unclear)
    }

    func testEverythingElseIsUnclear() {
        XCTAssertEqual(classify("no connection to daemon. Please make sure daemon is running."), .unclear)
        XCTAssertEqual(classify("Unknown exception: timeout"), .unclear)
        XCTAssertEqual(classify(""), .unclear)
        XCTAssertEqual(classify(rejected("double spend"), remaining: 1, total: 0), .unclear)
    }

    func testWalletIsStoredWheneverSomethingMayBeOut() {
        XCTAssertTrue(CommitResult.sent.storesWallet)
        XCTAssertTrue(CommitResult.unclear.storesWallet)
        XCTAssertFalse(CommitResult.rejected.storesWallet)
        XCTAssertFalse(CommitResult.inputsSpent.storesWallet)
    }

    func testOnlyAnUnclearOutcomeIsBroadcastAgain() {
        XCTAssertTrue(CommitResult.unclear.canRetry)
        for result in [CommitResult.sent, .rejected, .inputsSpent] {
            XCTAssertFalse(result.canRetry)
        }
    }
}

final class DaemonErrorTests: XCTestCase {
    func testNodeErrors() {
        for text in [
            "internal error: Failed to get earliest fork height",
            "failed to get output distribution",
            "failed to connect to daemon",
            "no connection to daemon. Please make sure daemon is running.",
            "daemon is busy. Please try again later.",
            "RPC error: timeout",
        ] {
            XCTAssertTrue(DaemonError.matches(text), text)
        }
    }

    func testFinalErrors() {
        for text in [
            "not enough money to transfer, overall balance only 1.000000000000, sent amount 2.000000000000",
            "Invalid destination address",
            "transaction is too big",
            "",
        ] {
            XCTAssertFalse(DaemonError.matches(text), text)
        }
    }
}

final class SendPriorityGateTests: XCTestCase {
    func testCountsWaitingSends() {
        let gate = SendPriorityGate()
        XCTAssertFalse(gate.isSendWaiting)

        gate.enter()
        gate.enter()
        XCTAssertTrue(gate.isSendWaiting)
        gate.leave()
        XCTAssertTrue(gate.isSendWaiting)
        gate.leave()
        XCTAssertFalse(gate.isSendWaiting)

        // An extra leave does not make the next send invisible.
        gate.leave()
        gate.enter()
        XCTAssertTrue(gate.isSendWaiting)
    }

    func testConcurrentUse() {
        let gate = SendPriorityGate()
        DispatchQueue.concurrentPerform(iterations: 200) { _ in
            gate.enter()
            gate.leave()
        }
        XCTAssertFalse(gate.isSendWaiting)
    }
}
