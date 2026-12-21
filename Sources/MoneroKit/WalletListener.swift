import CMonero
import Foundation
import HsToolKit

/// All fields are only touched on `queue`.
class WalletListener {
    private static let queueKey = DispatchSpecificKey<Bool>()

    private let queue = DispatchQueue(label: "monero.kit.wallet-listener-queue", qos: .utility)
    private var walletListenerPointer: UnsafeMutableRawPointer?
    private var walletPointer: UnsafeMutableRawPointer?
    private var isRunning = false
    // Identifies the current start(), so that a tick left over from an earlier one stops.
    private var pollId = 0
    private var lockedBalanceBlockHeight: UInt64?
    private var onNewTransaction: (() -> Void)?
    private let logger: Logger?

    init(logger: Logger?) {
        self.logger = logger
        queue.setSpecific(key: Self.queueKey, value: true)
    }

    private var isOnQueue: Bool {
        DispatchQueue.getSpecific(key: Self.queueKey) == true
    }

    private func checkListener(pollId: Int) {
        guard self.pollId == pollId, let walletListenerPointer else { return }

        do {
            let hasNewTransaction = try nativeCall { MONERO_cw_WalletListener_isNewTransactionExist(walletListenerPointer) }
            let newHeight = try nativeCall { MONERO_cw_WalletListener_height(walletListenerPointer) }

            if hasNewTransaction {
                // Reset first: a transaction that arrives during the callback sets the flag again
                // and is not lost.
                try nativeCall { MONERO_cw_WalletListener_resetIsNewTransactionExist(walletListenerPointer) }
                onNewTransaction?()
            }

            if let height = lockedBalanceBlockHeight, newHeight > height, newHeight - height >= Kit.confirmationsThreshold {
                onNewTransaction?()
                lockedBalanceBlockHeight = nil
            }
        } catch {
            logger?.nativeError(error, context: "checkListener")
        }

        scheduleNextCheck()
    }

    private func scheduleNextCheck() {
        guard isRunning else { return }

        queue.asyncAfter(deadline: .now() + 1) { [weak self, pollId] in
            self?.checkListener(pollId: pollId)
        }
    }

    /// Only called by MoneroCore.startServicesIfAllowed, with servicesStateLock held: the start is
    /// enqueued under the lock, so a later stopAndDrain() always runs after it. It must not wait
    /// for the queue, because the listener callback takes the same lock.
    func start(walletPointer: UnsafeMutableRawPointer, onNewTransaction: @escaping () -> Void) {
        queue.async { [weak self] in
            self?._start(walletPointer: walletPointer, onNewTransaction: onNewTransaction)
        }
    }

    private func _start(walletPointer: UnsafeMutableRawPointer, onNewTransaction: @escaping () -> Void) {
        guard !isRunning else { return }

        do {
            guard let listener = try nativeCall({ MONERO_cw_getWalletListener(walletPointer) }) else {
                throw MoneroCoreError.walletNotInitialized
            }
            try nativeCall { MONERO_Wallet_startRefresh(walletPointer) }
            walletListenerPointer = listener
        } catch {
            // Not marked as running, so that the next start tries again.
            logger?.nativeError(error, context: "startListener")
            return
        }

        isRunning = true
        pollId += 1
        self.walletPointer = walletPointer
        self.onNewTransaction = onNewTransaction

        scheduleNextCheck()
    }

    func stop() {
        if isOnQueue {
            _stop()
        } else {
            queue.async { [weak self] in self?._stop() }
        }
    }

    private func _stop() {
        isRunning = false
        onNewTransaction = nil
        walletListenerPointer = nil

        if let walletPointer {
            do {
                try nativeCall { MONERO_Wallet_stop(walletPointer) }
            } catch {
                logger?.nativeError(error, context: "stopListener")
            }
        }
        walletPointer = nil
    }

    /// stop() plus a wait for any in-flight listener tick to finish using its pointers. Call sites
    /// run on the kit lifecycle queue before the wallet is closed or stored.
    func stopAndDrain() {
        if isOnQueue {
            _stop()
        } else {
            queue.sync { _stop() }
        }
    }

    func setLockedBalanceHeight(height: UInt64) {
        queue.async { [weak self] in
            guard let self, lockedBalanceBlockHeight == nil else { return }
            lockedBalanceBlockHeight = height
        }
    }
}
