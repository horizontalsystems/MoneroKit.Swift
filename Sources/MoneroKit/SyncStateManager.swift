import CMonero
import Combine
import Foundation
import HsToolKit

class SyncStateManager {
    static let storeBlocksCount: UInt64 = 2000
    static let connectTimeout: TimeInterval = 30

    private var cancellables = Set<AnyCancellable>()
    private let reachabilityManager: ReachabilityManager
    private let logger: Logger?
    private let restoreHeight: UInt64

    private let queue = DispatchQueue(label: "io.horizontalsystems.monero_kit.core_state_queue", qos: .utility)

    // Guards every field below: they are used from the main, lifecycle, wallet and state queues.
    // Never held during a native call or a callback.
    private let lock = NSLock()
    private var isRunning = false
    private var walletPointer: UnsafeMutableRawPointer?
    // Identifies the current start(), so that a tick left over from an earlier one stops.
    private var pollId = 0
    private var connectStartTime: Date?
    private var lastStoredBlockHeight: UInt64 = 0
    private var isSynchronized: Bool = false
    private var daemonHeight: UInt64 = 0
    private var _walletHeight: UInt64 = 0
    private var _blockHeights: (UInt64, UInt64)?
    private var _state: WalletState = .notSynced(error: WalletStateError.notStarted)
    private var _onSyncStateChanged: ((WalletState) -> Void)?

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Called with the new state, outside of the lock, on the queue that changed the state.
    var onSyncStateChanged: ((WalletState) -> Void)? {
        get { locked { _onSyncStateChanged } }
        set { locked { _onSyncStateChanged = newValue } }
    }

    var state: WalletState {
        locked { _state }
    }

    var walletHeight: UInt64 {
        locked { _walletHeight }
    }

    var blockHeights: (UInt64, UInt64)? {
        locked { _blockHeights }
    }

    var chunkOfBlocksSynced: Bool {
        locked {
            // Blocks before restore height are synced without transactions
            if lastStoredBlockHeight < restoreHeight {
                return false
            }

            return lastStoredBlockHeight <= _walletHeight && _walletHeight - lastStoredBlockHeight >= Self.storeBlocksCount
        }
    }

    init(logger: Logger?, restoreHeight: UInt64, reachabilityManager: ReachabilityManager) {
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

        if daemonHeight == 0, let connectStartTime, Date().timeIntervalSince(connectStartTime) > Self.connectTimeout {
            return .notSynced(error: .statusError("Connection timed out"))
        }

        guard daemonHeight > 0, daemonHeight >= restoreHeight, _walletHeight >= restoreHeight else {
            return .connecting(waiting: false)
        }

        if daemonHeight == _walletHeight, isSynchronized {
            return .synced(lastBlockHeight: _walletHeight)
        }

        let (progress, remaining) = syncProgress(current: _walletHeight, target: daemonHeight, start: restoreHeight)
        return .syncing(progress: progress, remainingBlocksCount: remaining)
    }

    private func checkSyncState(pollId: Int) {
        // The pointer stays valid for the whole tick: stopAndDrain() waits for it to finish.
        guard let walletPtr = locked({ self.pollId == pollId ? walletPointer : nil }) else { return }

        let walletHeight: UInt64
        let daemonHeight: UInt64
        let isSynchronized: Bool

        do {
            walletHeight = try nativeCall { MONERO_Wallet_blockChainHeight(walletPtr) }
            isSynchronized = try nativeCall { MONERO_Wallet_synchronized(walletPtr) }
            let status = try nativeCall { MONERO_Wallet_status(walletPtr) }

            if status != 0 {
                // Not the native message: it can contain file paths and node addresses, and the
                // state is shown in the UI.
                logger?.error("Wallet is in error state (\(status))")
                set(state: .notSynced(error: WalletStateError.statusError("Wallet error (status \(status))")))

                // Continue polling - the wallet may recover
                scheduleNextCheck(pollId: pollId)
                return
            }

            daemonHeight = try nativeCall { MONERO_Wallet_daemonBlockChainHeight(walletPtr) }
        } catch {
            // The heights of the last successful tick stay: a zero here would not be real.
            logger?.nativeError(error, context: "checkSyncState")
            set(state: .notSynced(error: WalletStateError.statusError("Native exception")))

            scheduleNextCheck(pollId: pollId)
            return
        }

        let isReachable = reachabilityManager.isReachable

        let newState: WalletState = locked {
            if _walletHeight != walletHeight || self.daemonHeight != daemonHeight {
                _blockHeights = (walletHeight, daemonHeight)
            }

            _walletHeight = walletHeight
            self.daemonHeight = daemonHeight
            self.isSynchronized = isSynchronized

            if lastStoredBlockHeight < restoreHeight {
                lastStoredBlockHeight = walletHeight
            }

            return evaluateState(isReachable: isReachable)
        }

        set(state: newState)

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

    /// Only called by MoneroCore.startServicesIfAllowed, with servicesStateLock held. Does not
    /// wait for the state queue, whose callbacks take that lock.
    func start(walletPointer: UnsafeMutableRawPointer) {
        let startedPollId: Int? = locked {
            guard !isRunning else { return nil }
            isRunning = true
            pollId += 1
            self.walletPointer = walletPointer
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
            walletPointer = nil
        }
    }

    /// stop() plus a wait for any in-flight poll tick to finish using the wallet pointer. Must
    /// not be called from the poll queue itself; call sites run on the kit lifecycle queue,
    /// right before the wallet is closed or stored.
    func stopAndDrain() {
        stop()
        queue.sync {}
    }

    func walletStored() {
        locked { lastStoredBlockHeight = _walletHeight }
    }

    enum BackgroundSyncType: Int32 {
        case none = 0
        case `default` = 1
        case customPassword = 2
    }
}
