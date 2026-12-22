import Foundation

/// A transaction that is built and signed but not sent yet (`Kit.prepareSend`).
///
/// The kit keeps one prepared transaction at a time. It ends, and its native object is freed, when
/// its commit succeeds or is refused, when it is discarded, replaced by a newer prepare or by
/// `Kit.send`, or when the wallet is closed (stop, restart). A commit whose outcome is unclear
/// keeps it, so that `Kit.commit` can broadcast the very same transaction again.
public struct PreparedSend: Equatable {
    public let id: UUID
    /// What the recipient gets, in piconero. For a send of everything (`SendAmount.all`, or a
    /// selection of outputs sent in full) the fee is already taken out of it.
    public let amount: UInt64
    /// The fee of the built transaction(s), in piconero: what the commit pays, not an estimate.
    public let fee: UInt64
    /// A send too large for one transaction is split into several; `amount` and `fee` are sums.
    public let transactionCount: Int
    public let txHashes: [String]
    /// True when everything is sent and the fee came out of the amount.
    public let isSweep: Bool

    /// What leaves the wallet: amount plus fee.
    public var total: UInt64 {
        let (sum, overflow) = amount.addingReportingOverflow(fee)
        return overflow ? .max : sum
    }
}

/// Why `Kit.commit` did not send a prepared transaction.
///
/// `nothingWasSent` tells the two kinds apart. Where it is true, this prepared transaction was
/// never broadcast and preparing again is safe. Where it is false, a payment may exist: the
/// transaction list must be checked before anything is prepared and sent again.
///
/// A commit that reached out to the node and got no clear answer is not reported with this type
/// but as `MoneroCoreError.transactionCommitFailed`; the prepared transaction is then kept, and
/// `Kit.commit` with the same handle broadcasts the same transaction again.
public enum PreparedSendError: Error, Equatable {
    /// A newer `prepareSend`, or a `send`, replaced it before any commit of it.
    case superseded
    /// It was discarded before any commit of it.
    case discarded
    /// The wallet was closed or restarted before any commit of it.
    case walletClosed
    /// Older than `PreparedSendFreshness.maxAge`.
    case expired
    /// The unlocked balance went down since it was prepared: its inputs may be spent (a send from
    /// another device with the same seed) or frozen.
    case fundsChanged
    /// The wallet went back to a lower height since it was prepared: a chain reorganisation.
    case chainReorganized
    /// The node could not be reached before the broadcast. The prepared transaction is **kept**:
    /// `Kit.commit` with the same handle tries again.
    case nodeUnreachable
    /// The node refused it because its inputs are already spent. They may have been spent by an
    /// earlier send whose outcome was unclear: check the transaction list.
    case inputsAlreadySpent
    /// The node answered and refused it for another reason (a reorganisation the wallet has not
    /// seen yet, a fee that is too low now). The answering node did not relay it, but a node
    /// that passes transactions on to another one may have done so before refusing.
    case rejectedByNode
    /// The kit does not know what happened to it: it does not remember the handle (prepared by
    /// another kit instance, or long ago), or a commit of it had an unclear outcome and it was
    /// then replaced, discarded or closed with the wallet.
    case outcomeUnknown

    /// True when it is certain that this prepared transaction was never broadcast.
    public var nothingWasSent: Bool {
        switch self {
        case .superseded, .discarded, .walletClosed, .expired, .fundsChanged, .chainReorganized, .nodeUnreachable: return true
        case .inputsAlreadySpent, .rejectedByNode, .outcomeUnknown: return false
        }
    }
}

/// Fixed texts: safe to show and to log.
extension PreparedSendError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .superseded, .discarded, .walletClosed, .expired, .fundsChanged, .chainReorganized:
            return "The prepared transaction is out of date. Nothing was sent."
        case .nodeUnreachable:
            return "The node is unreachable. Nothing was sent."
        case .inputsAlreadySpent:
            return "The funds of this transaction are already spent. Check the transaction list before sending again."
        case .rejectedByNode:
            return "The node did not accept the transaction. Check the transaction list before sending again."
        case .outcomeUnknown:
            return "The prepared transaction is not available any more. Check the transaction list before sending again."
        }
    }
}

/// Holds the one prepared transaction and remembers how earlier ones ended.
///
/// `Payload` is the native pending transaction. Every function that ends a prepared transaction
/// returns its payload, and the slot forgets it: the caller frees it, so each payload is handed
/// out to be freed exactly once. Not thread safe: MoneroCore uses it on walletQueue only.
struct PreparedSendSlot<Payload> {
    static var endedLimit: Int { 16 }

    enum Outcome: Equatable {
        case sent(txHashes: [String])
        case notSent(PreparedSendError)
    }

    enum CommitStart {
        /// Broadcast it. `isRetry`: an earlier commit of it had an unclear outcome.
        case broadcast(Payload, isRetry: Bool)
        /// It was sent by an earlier commit: the same result again, nothing is broadcast.
        case alreadySent(txHashes: [String])
    }

    private(set) var current: (id: UUID, payload: Payload, attempted: Bool)?
    private var ended: [(id: UUID, outcome: Outcome)] = []

    /// Makes `payload` the prepared transaction. Returns the payload it replaced, to be freed.
    mutating func put(id: UUID, payload: Payload) -> Payload? {
        let replaced = end(.notSent(.superseded))
        current = (id, payload, false)
        return replaced
    }

    /// Ends the prepared transaction because a new one is about to be built. Returns the payload
    /// to free, if there is one.
    mutating func supersede() -> Payload? {
        end(.notSent(.superseded))
    }

    /// What a commit of `id` has to do. The prepared transaction stays in the slot until the
    /// commit reports how it went (`finishSent`, `finishNotSent`, `markUnclear`).
    func startCommit(id: UUID) throws -> CommitStart {
        if let current, current.id == id {
            return .broadcast(current.payload, isRetry: current.attempted)
        }
        switch outcome(of: id) {
        case let .sent(txHashes): return .alreadySent(txHashes: txHashes)
        case let .notSent(reason): throw reason
        }
    }

    /// The commit's outcome is unclear: the transaction stays, to be broadcast again, and from
    /// here on the slot no longer says of it that nothing was sent.
    mutating func markUnclear(id: UUID) {
        guard current?.id == id else { return }
        current?.attempted = true
    }

    /// The commit sent it. Returns the payload to free.
    mutating func finishSent(id: UUID, txHashes: [String]) -> Payload? {
        guard current?.id == id else { return nil }
        return end(.sent(txHashes: txHashes), exact: true)
    }

    /// The commit did not send it, for `reason`. Returns the payload to free.
    mutating func finishNotSent(id: UUID, reason: PreparedSendError) -> Payload? {
        guard current?.id == id else { return nil }
        return end(.notSent(reason), exact: true)
    }

    /// Returns the payload to free, nil when `id` is not the prepared transaction (already ended).
    mutating func discard(id: UUID) -> Payload? {
        guard current?.id == id else { return nil }
        return end(.notSent(.discarded))
    }

    /// For the close of the wallet. Returns the payload to free, if there is one.
    mutating func close() -> Payload? {
        end(.notSent(.walletClosed))
    }

    /// An id the slot does not remember was prepared by another wallet instance, or too long ago:
    /// nothing is known about it, also not that it was never sent.
    func outcome(of id: UUID) -> Outcome {
        ended.last { $0.id == id }?.outcome ?? .notSent(.outcomeUnknown)
    }

    /// `exact`: the outcome is what the commit found. Otherwise a transaction whose commit was
    /// unclear ends as `.outcomeUnknown`, whatever ended it.
    private mutating func end(_ outcome: Outcome, exact: Bool = false) -> Payload? {
        guard let current else { return nil }
        self.current = nil

        ended.append((current.id, !exact && current.attempted ? .notSent(.outcomeUnknown) : outcome))
        if ended.count > Self.endedLimit {
            ended.removeFirst(ended.count - Self.endedLimit)
        }
        return current.payload
    }
}

/// What makes a prepared transaction stale between its build and its first commit.
///
/// A built Monero transaction has no expiry of its own. It stops being valid when one of its
/// inputs is spent or when a reorganisation removes an input or a ring member. Neither can be
/// read from the built transaction through the wallet library, so the commit checks what the
/// wallet does know, and the node has the last word:
/// - the unlocked balance of the account went down: an unlocked output was spent, frozen or
///   removed. The total balance is not used: it counts incoming payments that are still in the
///   pool and goes down when one of them is dropped.
/// - the wallet height went down: the wallet followed a reorganisation;
/// - it is older than `maxAge`: its ring members and its fee were picked for the chain as it
///   was then, and the screen showing it has been left open for long.
///
/// A second commit of the same transaction (after an unclear outcome) is not checked: sending the
/// same transaction again is always safe, and the balance may be lower because it did go out.
enum PreparedSendFreshness {
    /// Five block times.
    static let maxAge: TimeInterval = 10 * 60

    /// From this age on the connection to the node is opened again before the broadcast: the
    /// socket may have died meanwhile (network change, background, node restart), and wallet2
    /// notices that only when a request fails, which for a broadcast is an unclear outcome.
    /// Below it the build has just used the connection, and the handshake is not paid for.
    static let reconnectAge: TimeInterval = 30

    struct Snapshot: Equatable {
        let unlockedBalance: UInt64
        let walletHeight: UInt64
        /// Seconds of a monotonic clock that keeps counting while the device sleeps.
        let time: TimeInterval
    }

    static func staleReason(prepared: Snapshot, current: Snapshot) -> PreparedSendError? {
        if current.walletHeight < prepared.walletHeight {
            return .chainReorganized
        }
        if current.unlockedBalance < prepared.unlockedBalance {
            return .fundsChanged
        }
        // A clock that went back is not a reason to send something of unknown age.
        let age = current.time - prepared.time
        if age < 0 || age > maxAge {
            return .expired
        }
        return nil
    }

    static func now() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }
}

/// The steps of one commit, decided from what is known before it talks to the node.
struct CommitPlan: Equatable {
    /// Compare the wallet with the snapshot taken at the build (`PreparedSendFreshness`).
    let checkFreshness: Bool
    /// Ask the wallet whether it already has the transactions: an earlier unclear commit may
    /// have sent them, and they may be mined by now.
    let checkAlreadyKnown: Bool
    /// Open the connection to the node again before the broadcast.
    let reconnectFirst: Bool

    /// - oneStep: `Kit.send`, where the commit follows the build at once.
    /// - isRetry: an earlier commit of this transaction had an unclear outcome.
    /// - age: seconds since the build, nil when unknown.
    static func make(oneStep: Bool, isRetry: Bool, age: TimeInterval?) -> CommitPlan {
        if oneStep {
            return CommitPlan(checkFreshness: false, checkAlreadyKnown: false, reconnectFirst: false)
        }
        if isRetry {
            return CommitPlan(checkFreshness: false, checkAlreadyKnown: true, reconnectFirst: true)
        }
        let old = age.map { $0 < 0 || $0 >= PreparedSendFreshness.reconnectAge } ?? true
        return CommitPlan(checkFreshness: true, checkAlreadyKnown: false, reconnectFirst: old)
    }

    /// What a failed reconnect before the broadcast means. On the first commit nothing has been
    /// sent yet. On a retry the earlier commit may have sent it.
    static func reconnectFailure(isRetry: Bool) -> Error {
        isRetry ? MoneroCoreError.transactionCommitFailed(MoneroCore.maybeSentMessage) : PreparedSendError.nodeUnreachable
    }
}

/// How a send is asked from the wallet library.
enum SendPlan {
    /// - nativeAmount: the amount for the bridge, 0 for "send everything".
    /// - isSweep: everything is sent and the fee comes out of the amount.
    ///
    /// Spending the exact sum of a selection of outputs is a sweep of those outputs: the fee must
    /// come out of the amount, which only the sweep supports. Android's kit does the same.
    static func resolve(amount: SendAmount, selectedSum: UInt64?) throws -> (nativeAmount: UInt64, isSweep: Bool) {
        let requested = try amount.resolvedValue() // 0 for .all

        if requested == 0 {
            return (0, true)
        }
        if let selectedSum, requested == selectedSum {
            return (0, true)
        }
        return (requested, false)
    }
}

/// How one broadcast of a pending transaction went.
enum CommitResult: Equatable {
    /// The node took every transaction.
    case sent
    /// The node refused it as a double spend, and took none of the transactions.
    case inputsSpent
    /// The node checked it and refused it for another reason, and took none of the transactions.
    case rejected
    /// Anything else: the request may have reached the node, a part of a split send went out, or
    /// the node's answer does not say what it did with the transaction.
    case unclear

    /// - commitReturned: the result of the native commit. It stays false for good once a commit
    ///   of the same object has failed, so it only counts when true.
    /// - errorText: the wallet library's message, only matched against fixed texts.
    /// - remaining: transactions still held by the pending transaction (sent ones are removed).
    /// - total: transactions it was built with.
    ///
    /// The node's answers, from `core_rpc_server::on_send_raw_tx`:
    /// - a status of "Failed" with a reason from its own validation ("double spend", "invalid
    ///   input", "fee too low", ...) means it did not add or relay the transaction;
    /// - "BUSY" does not: a node that is still syncing and has a bootstrap daemon first passes
    ///   the transaction on to that daemon, which relays it, and then answers busy;
    /// - "tx sanity check failed" does not either: the same node runs that check after passing
    ///   the transaction on;
    /// - a refusal without a reason says nothing about what happened.
    static func classify(commitReturned: Bool, errorText: String, remaining: Int, total: Int) -> CommitResult {
        // None left is what says all are out (as monero-kit-android `broadcastTransaction`).
        if commitReturned || remaining == 0 {
            return .sent
        }
        guard total > 0, remaining == total else { return .unclear }

        let text = errorText.lowercased()
        guard text.contains("rejected by daemon"), let range = text.range(of: "reason: ") else { return .unclear }

        let reason = text[range.upperBound...]
        if reason.contains("sanity check") || reason.contains("not relayed") {
            return .unclear
        }
        if reason.contains("double spend") {
            return .inputsSpent
        }
        return reason.trimmingCharacters(in: .whitespaces).isEmpty ? .unclear : .rejected
    }

    /// Whether the wallet file is stored right after the commit: whenever something went out or
    /// may have gone out, so that a kill of the app does not lose the record of the spend.
    var storesWallet: Bool {
        switch self {
        case .sent, .unclear: return true
        case .inputsSpent, .rejected: return false
        }
    }

    /// Whether broadcasting the same transaction again can change the outcome.
    var canRetry: Bool {
        self == .unclear
    }
}

/// Errors of a transaction build that mean the node did not answer, not that the transaction is
/// impossible. Same list as monero-kit-android `WalletService.isDaemonError`: wallet2 reports a
/// node that stopped answering as "internal error: Failed to get ..." (height, fork height, fee
/// estimate, output distribution), a connection loss or a busy daemon.
enum DaemonError {
    static func matches(_ errorText: String) -> Bool {
        let text = errorText.lowercased()
        return text.contains("failed to get")
            || text.contains("failed to connect")
            || text.contains("connection to daemon")
            || text.contains("daemon is busy")
            || text.contains("rpc error")
    }
}

/// Counts the sends that wait for the wallet queue, so that queued refreshes let them go first.
final class SendPriorityGate {
    private let lock = NSLock()
    private var waiting = 0

    var isSendWaiting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return waiting > 0
    }

    func enter() {
        lock.lock()
        waiting += 1
        lock.unlock()
    }

    func leave() {
        lock.lock()
        waiting = max(0, waiting - 1)
        lock.unlock()
    }
}

func elapsedMilliseconds(since start: TimeInterval) -> Int {
    Int(max(0, (PreparedSendFreshness.now() - start) * 1000).rounded())
}
