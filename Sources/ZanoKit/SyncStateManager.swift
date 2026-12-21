import Combine
import Foundation
import HsToolKit

class SyncStateManager {
    static let storeBlocksCount: UInt64 = 2000
    static let connectTimeout: TimeInterval = 30

    private var cancellables = Set<AnyCancellable>()
    private let reachabilityManager: ReachabilityManager
    private let logger: Logger?
    private let api: ZanoWalletAPI
    private let restoreHeight: UInt64

    private let queue = DispatchQueue(label: "io.horizontalsystems.zano_kit.core_state_queue", qos: .userInitiated)

    // Guards every field below: they are used from the main, lifecycle, wallet and state queues.
    // Never held during a native call or a callback.
    private let lock = NSLock()
    private var isRunning = false
    private var walletId: Int64?
    // Identifies the current start(), so that a tick left over from an earlier one stops.
    private var pollId = 0
    private var connectStartTime: Date?
    private var lastStoredBlockHeight: UInt64 = 0
    private var daemonHeight: UInt64 = 0
    private var walletHeight: UInt64 = 0
    private var lastRefreshedHeight: UInt64 = 0
    private var _blockHeights: (UInt64, UInt64)?
    private var isDaemonConnected: Bool = false
    private var _isInLongRefresh: Bool = false
    private var _state: WalletState = .notSynced(error: WalletStateError.notStarted)
    private var _onSyncStateChanged: ((WalletState) -> Void)?
    private var _onSyncedPoll: (() -> Void)?
    private var _onBlockHeightsChanged: (() -> Void)?

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // The callbacks run outside of the lock, on the queue that caused them.

    var onSyncStateChanged: ((WalletState) -> Void)? {
        get { locked { _onSyncStateChanged } }
        set { locked { _onSyncStateChanged = newValue } }
    }

    var onSyncedPoll: (() -> Void)? {
        get { locked { _onSyncedPoll } }
        set { locked { _onSyncedPoll = newValue } }
    }

    var onBlockHeightsChanged: (() -> Void)? {
        get { locked { _onBlockHeightsChanged } }
        set { locked { _onBlockHeightsChanged = newValue } }
    }

    var state: WalletState {
        locked { _state }
    }

    var blockHeights: (UInt64, UInt64)? {
        locked { _blockHeights }
    }

    var isInLongRefresh: Bool {
        locked { _isInLongRefresh }
    }

    var chunkOfBlocksSynced: Bool {
        locked { _chunkOfBlocksSynced }
    }

    // Must be read with the lock held.
    private var _chunkOfBlocksSynced: Bool {
        if lastStoredBlockHeight < restoreHeight {
            return false
        }
        return lastStoredBlockHeight <= walletHeight && walletHeight - lastStoredBlockHeight >= Self.storeBlocksCount
    }

    init(api: ZanoWalletAPI, logger: Logger?, restoreHeight: UInt64, reachabilityManager: ReachabilityManager) {
        self.api = api
        self.logger = logger
        self.reachabilityManager = reachabilityManager
        self.restoreHeight = restoreHeight

        reachabilityManager.$isReachable
            .receive(on: queue)
            .sink { [weak self] isReachable in
                self?.set(state: .idle(daemonReachable: isReachable))
            }
            .store(in: &cancellables)
    }

    func set(state: WalletState) {
        let callback: ((WalletState) -> Void)? = locked {
            guard _state != state else { return nil }
            _state = state
            return _onSyncStateChanged
        }

        callback?(state)
    }

    // Must be called with the lock held.
    private func evaluateState(isReachable: Bool) -> WalletState {
        guard isReachable else {
            return .idle(daemonReachable: false)
        }

        if !isDaemonConnected {
            if let connectStartTime, Date().timeIntervalSince(connectStartTime) > Self.connectTimeout {
                return .notSynced(error: .statusError("Connection timed out"))
            }
            return .connecting(waiting: false)
        }

        guard daemonHeight > 0 else {
            return .connecting(waiting: false)
        }

        // Check if synced (allow 1-2 blocks difference since daemon keeps getting new blocks)
        if daemonHeight <= 2 || walletHeight >= daemonHeight - 2, !_isInLongRefresh {
            return .synced
        }

        // Calculate sync progress
        let effectiveRestoreHeight = min(restoreHeight, daemonHeight)
        guard daemonHeight > effectiveRestoreHeight else {
            return .synced
        }

        _blockHeights = (walletHeight, daemonHeight)
        let (progress, remaining) = syncProgress(current: walletHeight, target: daemonHeight, start: effectiveRestoreHeight)
        return .syncing(progress: progress, remainingBlocksCount: remaining)
    }

    private func checkSyncState(pollId: Int) {
        guard let wid = locked({ self.pollId == pollId ? walletId : nil }) else { return }

        // Call get_wallet_status to get sync info
        let response: String?
        do {
            response = try api.getWalletStatus(walletId: wid)
        } catch {
            // The heights of the last successful tick stay; the state must not stay "syncing".
            logger?.nativeError(error, context: "checkSyncState")
            set(state: .notSynced(error: .statusError("The wallet status is not available")))
            scheduleNextCheck(pollId: pollId)
            return
        }

        // Without a status the heights of the last successful tick stay, and the state must not
        // stay "syncing".
        guard let resultJson = response,
              let data = resultJson.data(using: .utf8),
              let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            logger?.error("Failed to get wallet status")
            set(state: .notSynced(error: .statusError("The wallet status is not available")))
            scheduleNextCheck(pollId: pollId)
            return
        }

        // Parse status response
        // {
        //   "current_daemon_height": 2809788,
        //   "current_wallet_height": 2282031,
        //   "is_daemon_connected": true,
        //   "is_in_long_refresh": true,
        //   "progress": 0,
        //   "wallet_state": 1
        // }

        let isReachable = reachabilityManager.isReachable

        let heightsChanged: Bool
        let wasInLongRefresh: Bool
        let isInLongRefresh: Bool
        let newState: WalletState
        let chunkSyncedAtTransition: Bool
        let stateChanged: Bool
        let walletHeight: UInt64
        let daemonHeight: UInt64

        do {
            lock.lock()
            defer { lock.unlock() }

            let prevWalletHeight = self.walletHeight
            let prevDaemonHeight = self.daemonHeight

            // JSON numbers come as NSNumber, need to convert properly
            if let height = status["current_wallet_height"] as? NSNumber {
                self.walletHeight = height.uint64Value
            }
            if let height = status["current_daemon_height"] as? NSNumber {
                self.daemonHeight = height.uint64Value
            }
            isDaemonConnected = status["is_daemon_connected"] as? Bool ?? false

            wasInLongRefresh = _isInLongRefresh
            isInLongRefresh = status["is_in_long_refresh"] as? Bool ?? false
            _isInLongRefresh = isInLongRefresh

            if lastStoredBlockHeight < restoreHeight {
                lastStoredBlockHeight = self.walletHeight
            }

            walletHeight = self.walletHeight
            daemonHeight = self.daemonHeight

            heightsChanged = walletHeight != prevWalletHeight || daemonHeight != prevDaemonHeight
            if heightsChanged {
                _blockHeights = (walletHeight, daemonHeight)
            }

            newState = evaluateState(isReachable: isReachable)

            // Captured before the state is set: its callback is ZanoCore's onSyncStateChanged,
            // which reads chunkOfBlocksSynced and enqueues walletStored() on walletQueue — by the
            // time transitionRefreshed is evaluated below, the checkpoint may already have
            // advanced and a second read would disagree with what ZanoCore acted on.
            chunkSyncedAtTransition = _chunkOfBlocksSynced
            stateChanged = _state != newState
        }

        if heightsChanged {
            onBlockHeightsChanged?()
        }

        logger?.debug("Sync: wallet=\(walletHeight), daemon=\(daemonHeight), longRefresh=\(isInLongRefresh) -> \(newState.description)")

        set(state: newState)

        // ZanoCore already refreshes from onSyncStateChanged: unconditionally when the state
        // enters .synced, and when it enters .syncing at a chunk boundary. Both are common right
        // after a long refresh ends, so dispatching again below would put a second full
        // getbalance + get_recent_txs_and_info(count: 1000) back-to-back on the same serial
        // queue for no new data.
        let transitionRefreshed: Bool = {
            guard stateChanged else { return false }
            switch newState {
            case .synced: return true
            case .syncing: return chunkSyncedAtTransition
            default: return false
            }
        }()

        var shouldRefresh = false

        // The core refuses EVERY wallet JSON-RPC while a long refresh is running
        // (wallets_manager::invoke returns API_RETURN_CODE_BUSY when long_refresh_in_progress),
        // so balance and transactions are unreadable for its whole duration. The instant it
        // clears is our first — and possibly only — window: the daemon may already have advanced
        // far enough for the worker to start another long refresh on its next pass, in which case
        // waiting for .synced would never fire.
        //
        // Deliberately does not advance lastRefreshedHeight. This only enqueues work on
        // walletQueue; by the time it runs, isInLongRefresh may have flipped back or the invoke
        // may return BUSY, so nothing is guaranteed to have been read. Advancing here would
        // disarm the height check below and leave balance and history stale until some later
        // state transition.
        if wasInLongRefresh, !isInLongRefresh {
            shouldRefresh = true
        }

        // Otherwise refresh only when the wallet advanced, so a synced idle wallet doesn't poll.
        if case .synced = newState {
            locked {
                if walletHeight > lastRefreshedHeight {
                    lastRefreshedHeight = walletHeight
                    shouldRefresh = true
                }
            }
        }

        if shouldRefresh, !transitionRefreshed {
            onSyncedPoll?()
        }

        scheduleNextCheck(pollId: pollId)
    }

    private func scheduleNextCheck(pollId: Int) {
        guard locked({ isRunning && self.pollId == pollId }) else { return }

        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.checkSyncState(pollId: pollId)
        }
    }

    func validateReachable() {
        if !reachabilityManager.isReachable {
            set(state: .idle(daemonReachable: false))
        }
    }

    /// Only called by ZanoCore.startServicesIfAllowed, with servicesStateLock held. Does not wait
    /// for the state queue, whose callbacks take that lock.
    func start(walletId: Int64) {
        let startedPollId: Int? = locked {
            guard !isRunning else { return nil }
            isRunning = true
            pollId += 1
            self.walletId = walletId
            connectStartTime = Date()
            return pollId
        }

        if let startedPollId {
            scheduleNextCheck(pollId: startedPollId)
        }
    }

    func stop() {
        locked {
            isRunning = false
            connectStartTime = nil
            walletId = nil
        }
    }

    /// stop() plus a wait for any in-flight poll tick to leave the C API. Must not be called from
    /// the poll queue itself; call sites run on the kit lifecycle queue, right before the wallet
    /// is closed and the library deinited.
    func stopAndDrain() {
        stop()
        queue.sync {}
    }

    func walletStored() {
        locked { lastStoredBlockHeight = walletHeight }
    }
}
