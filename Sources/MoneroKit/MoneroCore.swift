import CMonero
import Combine
import Foundation
import HsToolKit

class MoneroCore {
    weak var delegate: MoneroCoreDelegate?

    // Serial: delegate callbacks must never overlap - downstream Rx subjects are not
    // built for concurrent emission, and ordering must be predictable.
    let globalEventQueue = DispatchQueue(label: "io.horizontalsystems.monero_kit.event_queue", qos: .utility)
    private let walletQueue = DispatchQueue(label: "io.horizontalsystems.monero_kit.wallet_queue", qos: .utility)

    private var wallet: MoneroWallet
    private var stateManager: SyncStateManager
    private var walletListener: WalletListener
    private var networkType: NetworkType = .mainnet
    private var walletManagerPointer: UnsafeMutableRawPointer?

    // Set while the wallet is paused or closed. Every start of the poll or the listener checks it
    // in startServicesIfAllowed while holding the lock. Lock order: servicesStateLock, then the
    // SyncStateManager lock.
    private let servicesStateLock = NSLock()
    private var servicesStopped = false

    // Only touched on walletQueue.
    private var walletPointer: UnsafeMutableRawPointer?
    private var startError: WalletStateError?

    private let walletPath: String
    private let walletPassword: String
    private let logger: Logger?
    private let moneroCoreLogLevel: Int32? // 0..4
    private var restoreHeight: UInt64 = 0
    private let accountLock = NSLock()
    private var _account: UInt32
    let node: Node

    // The last reported values, nil when the next report must not be skipped. The balance starts
    // as the stored one, so that any other value, a real zero included, is reported. Only
    // touched on walletQueue.
    private var lastAccounts: [AccountInfo]?

    // Outputs of confirmed self-sends that have no destinations, by SelfSendOutputs.key. Reading
    // the outputs is slow on a wallet with many of them, so once a transaction is final they are
    // read only once. Only touched on walletQueue.
    private var selfSendOutputs: [String: [Transaction.Output]] = [:]
    private var lastBalance: (account: UInt32, balance: Balance)?

    // The one transaction that is built and waits for its commit. Only touched on walletQueue.
    private var preparedSends = PreparedSendSlot<BuiltTransaction>()
    private let sendGate = SendPriorityGate()

    private func publish(accounts: [AccountInfo]) {
        guard lastAccounts != accounts else { return }
        lastAccounts = accounts
        globalEventQueue.async { [weak self] in
            self?.delegate?.accountsDidChange(accounts: accounts)
        }
    }

    private func publish(balance: Balance, account: UInt32) {
        if let lastBalance, lastBalance.account == account, lastBalance.balance == balance { return }
        lastBalance = (account, balance)
        globalEventQueue.async { [weak self] in
            self?.delegate?.balanceDidChange(balance: balance, account: account)
        }
    }

    /// Makes the next refresh report balance and accounts even when they did not change. Called
    /// when the reported values were not stored.
    func invalidateCache() {
        walletQueue.async { [weak self] in
            self?.lastAccounts = nil
            self?.lastBalance = nil
        }
    }

    var account: UInt32 {
        accountLock.lock()
        defer { accountLock.unlock() }
        return _account
    }

    var state: WalletState {
        stateManager.state
    }

    var blockHeights: (UInt64, UInt64)? {
        stateManager.blockHeights
    }

    init(wallet: MoneroWallet, account: UInt32, initialBalance: Balance?, walletPath: String, walletPassword: String, node: Node, restoreHeight: UInt64, networkType: NetworkType, reachabilityManager: ReachabilityManager, logger: Logger?, moneroCoreLogLevel: Int32?) {
        self.wallet = wallet
        _account = account
        lastBalance = initialBalance.map { (account, $0) }
        self.walletPath = walletPath
        self.walletPassword = walletPassword
        self.node = node
        self.restoreHeight = restoreHeight
        self.networkType = networkType
        self.logger = logger
        self.moneroCoreLogLevel = moneroCoreLogLevel
        stateManager = SyncStateManager(logger: logger, restoreHeight: restoreHeight, reachabilityManager: reachabilityManager)
        walletListener = WalletListener(logger: logger)

        do {
            walletManagerPointer = try nativeCall { MONERO_WalletManagerFactory_getWalletManager() }
        } catch {
            logger?.nativeError(error, context: "getWalletManager")
        }

        stateManager.onSyncStateChanged = { [weak self] state in
            self?.onSyncStateChanged(state)
        }
    }

    deinit {
        wallet.clear()
    }

    // For calls whose failure must not stop the caller.
    private func attempt(_ context: String, _ body: () throws -> Void) {
        do {
            try body()
        } catch {
            logger?.nativeError(error, context: context)
        }
    }

    private func openWallet() throws {
        guard let walletManagerPointer else {
            throw MoneroCoreError.walletNotInitialized
        }

        if let moneroCoreLogLevel {
            attempt("setLogLevel") {
                try nativeCall { MONERO_WalletManagerFactory_setLogLevel(moneroCoreLogLevel) }
            }
        }

        let walletExists = try nativeCall { MONERO_WalletManager_walletExists(walletManagerPointer, walletPath) }

        let openedWalletPtr = walletExists
            ? try nativeCall { MONERO_WalletManager_openWallet(walletManagerPointer, walletPath, walletPassword, networkType.rawValue) }
            : try recoverWallet(walletManagerPointer: walletManagerPointer)

        guard let walletPtr = openedWalletPtr else {
            throw MoneroCoreError.walletRecoveryFailed(walletExists ? "The wallet could not be opened" : "The wallet could not be restored")
        }

        do {
            // The status goes first. A wallet file that cannot be read (damaged, or a wrong
            // password) is reported as a start error, and its files and the storage stay: only
            // a readable wallet with another restore height is restored again.
            let status = try nativeCall { MONERO_Wallet_status(walletPtr) }
            guard status == 0 else {
                logger?.error("Opening wallet failed with status \(status)")
                throw MoneroCoreError.walletRecoveryFailed(walletExists ? "The wallet could not be opened" : "The wallet could not be restored")
            }

            if walletExists {
                let currentRestoreHeight = try nativeCall { MONERO_Wallet_getRefreshFromBlockHeight(walletPtr) }

                if currentRestoreHeight != restoreHeight {
                    if canRestore {
                        throw MoneroCoreError.restoreHeightDontMatch
                    }

                    // The seed was cleared after the first open, so a restore is not possible
                    // now: the readable wallet is used, and a new kit restores it.
                    logger?.warning("Restore height differs; kept until the seed is loaded again")
                }
            }

            try initDaemon(walletPtr: walletPtr)
        } catch {
            closeWallet(walletManagerPointer: walletManagerPointer, walletPtr: walletPtr)
            throw error
        }

        walletQueue.sync { walletPointer = walletPtr }
        wallet.clear()
    }

    /// False once the secret was cleared after the first open: the wallet files must then stay,
    /// because a restore is not possible until the kit is created again with the seed.
    var canRestore: Bool {
        !wallet.isCleared
    }

    private func recoverWallet(walletManagerPointer: UnsafeMutableRawPointer) throws -> UnsafeMutableRawPointer? {
        // An empty seed, address or view key would create a wallet anyone can derive.
        guard canRestore else {
            throw MoneroCoreError.seedRequired
        }

        switch wallet {
        case let .bip39(mnemonic, passphrase):
            let legacySeed = try legacySeedFromBip39(mnemonic: mnemonic, passphrase: passphrase)

            return try nativeCall {
                MONERO_WalletManager_recoveryWallet(
                    walletManagerPointer,
                    walletPath,
                    walletPassword,
                    legacySeed,
                    networkType.rawValue,
                    restoreHeight,
                    1,
                    ""
                )
            }

        case let .legacy(mnemonic, passphrase):
            let seed = mnemonic.joined(separator: " ").decomposedStringWithCompatibilityMapping

            return try nativeCall {
                MONERO_WalletManager_recoveryWallet(
                    walletManagerPointer,
                    walletPath,
                    walletPassword,
                    seed,
                    networkType.rawValue,
                    restoreHeight,
                    1,
                    passphrase
                )
            }

        case let .polyseed(mnemonic, passphrase):
            let seed = mnemonic.joined(separator: " ").decomposedStringWithCompatibilityMapping

            return try nativeCall {
                MONERO_WalletManager_createWalletFromPolyseed(
                    walletManagerPointer,
                    walletPath,
                    walletPassword,
                    networkType.rawValue,
                    seed,
                    passphrase,
                    false,
                    restoreHeight,
                    1
                )
            }

        case let .watch(address, viewKey):
            return try nativeCall {
                MONERO_WalletManager_createWalletFromKeys(
                    walletManagerPointer,
                    walletPath,
                    walletPassword,
                    "",
                    networkType.rawValue,
                    restoreHeight,
                    address,
                    viewKey,
                    "",
                    1
                )
            }
        }
    }

    private func initDaemon(walletPtr: UnsafeMutableRawPointer) throws {
        let daemonAddress = node.url.absoluteString

        let initSuccess = try nativeCall {
            MONERO_Wallet_init(walletPtr, daemonAddress, 0, node.login ?? "", node.password ?? "", true, false, "")
        }
        guard initSuccess else {
            throw MoneroCoreError.daemonInitFailed("The node could not be set up")
        }

        try nativeCall { MONERO_Wallet_setTrustedDaemon(walletPtr, node.isTrusted) }
    }

    private func closeWallet(walletManagerPointer: UnsafeMutableRawPointer, walletPtr: UnsafeMutableRawPointer) {
        attempt("closeWallet") {
            let closed = try nativeCall { MONERO_WalletManager_closeWallet(walletManagerPointer, walletPtr, false) }
            if !closed {
                logger?.error("Closing wallet failed")
            }
        }
    }

    private func onSyncStateChanged(_ newState: WalletState) {
        globalEventQueue.async { [weak self] in
            guard let self else { return }
            // The current state, not newState: two changes from different queues may arrive here
            // in the opposite order, and the last event must carry the actual state.
            delegate?.walletStateDidChange(state: state)
        }

        switch newState {
        case .connecting, .notSynced: ()

        case .synced:
            refresh()
            stateManager.walletStored()

        case .syncing:
            if stateManager.chunkOfBlocksSynced {
                refresh()
                stateManager.walletStored()
            }

        case let .idle(daemonReachable):
            daemonReachable ? handleDaemonReachable() : stopWalletServices()
        }
    }

    private func storeWallet(walletPointer: UnsafeMutableRawPointer) {
        attempt("storeWallet") {
            let stored = try nativeCall { MONERO_Wallet_store(walletPointer, walletPath) }
            if !stored {
                logger?.error("Storing wallet failed")
            }
        }
    }

    // Each of the update functions below reads all its values before it reports anything. When a
    // native call fails, nothing is reported and the previous values stay.

    private func updateBalance(walletPointer: UnsafeMutableRawPointer, account: UInt32) throws {
        let allBalance = try nativeCall { MONERO_Wallet_balance(walletPointer, account) }
        let unlocked = try nativeCall { MONERO_Wallet_unlockedBalance(walletPointer, account) }
        publish(balance: Balance(all: allBalance, unlocked: unlocked), account: account)
    }

    private func updateSubaddresses(walletPointer: UnsafeMutableRawPointer, account: UInt32) throws {
        var fetchedAddresses: [SubAddress] = []
        let count = try max(0, Int(clamping: nativeCall { MONERO_Wallet_numSubaddresses(walletPointer, account) }))

        for i in 0 ..< count {
            if let address = try nativeString({ MONERO_Wallet_address(walletPointer, UInt64(account), UInt64(i)) }) {
                fetchedAddresses.append(.init(address: address, index: i, accountIndex: account))
            }
        }

        globalEventQueue.async { [weak self] in
            self?.delegate?.subAddresssesDidChange(subAddresses: fetchedAddresses, account: account)
        }
    }

    private func updateAccounts(walletPointer: UnsafeMutableRawPointer) throws {
        let count = try nativeCall { MONERO_Wallet_numSubaddressAccounts(walletPointer) }
        var fetchedAccounts: [AccountInfo] = []

        for i in 0 ..< UInt32(clamping: count) {
            var label = try nativeString { MONERO_Wallet_getSubaddressLabel(walletPointer, i, 0) }
            if let _label = label, _label.isEmpty { label = nil }

            let all = try nativeCall { MONERO_Wallet_balance(walletPointer, i) }
            let unlocked = try nativeCall { MONERO_Wallet_unlockedBalance(walletPointer, i) }
            let balance = BalanceInfo(all: Int64(clamping: all), unlocked: Int64(clamping: unlocked))

            fetchedAccounts.append(AccountInfo(index: i, label: label, balance: balance))
        }

        publish(accounts: fetchedAccounts)
    }

    private func updateTransactions(walletPointer: UnsafeMutableRawPointer) throws {
        guard let historyPtr = try nativeCall({ MONERO_Wallet_history(walletPointer) }) else { return }

        try nativeCall { MONERO_TransactionHistory_refresh(historyPtr) }

        let count = try max(0, nativeCall { MONERO_TransactionHistory_count(historyPtr) })
        var fetchedTransactions: [Transaction] = []

        for i in 0 ..< count {
            guard let txInfoPtr = try nativeCall({ MONERO_TransactionHistory_transaction(historyPtr, i) }) else { continue }

            let directionRaw = try nativeCall { MONERO_TransactionInfo_direction(txInfoPtr) }
            guard let direction = Transaction.Direction(rawValue: directionRaw) else { continue }

            let hash = try nativeString { MONERO_TransactionInfo_hash(txInfoPtr) } ?? "N/A"

            var subaddrIndices: [Int] = []
            if let subaddrIndicesStr = try nativeString({ MONERO_TransactionInfo_subaddrIndex(txInfoPtr, " ") }) {
                subaddrIndices = subaddrIndicesStr.split(separator: " ").compactMap { Int($0) }
            }

            var note = try nativeString { MONERO_Wallet_getUserNote(walletPointer, hash) }
            if let _note = note, _note.isEmpty { note = nil }

            // The destinations, without the change. Only the wallet that sent the transaction
            // has them: they are empty after a restore from seed.
            var transfers: [Transaction.Transfer] = []
            if direction == .out {
                let transfersCount = try max(0, nativeCall { MONERO_TransactionInfo_transfers_count(txInfoPtr) })
                for j in 0 ..< transfersCount {
                    try transfers.append(Transaction.Transfer(
                        amount: nativeCall { MONERO_TransactionInfo_transfers_amount(txInfoPtr, j) },
                        address: nativeString { MONERO_TransactionInfo_transfers_address(txInfoPtr, j) } ?? ""
                    ))
                }
            }

            let transaction = try Transaction(
                direction: direction,
                isPending: nativeCall { MONERO_TransactionInfo_isPending(txInfoPtr) },
                isFailed: nativeCall { MONERO_TransactionInfo_isFailed(txInfoPtr) },
                amount: nativeCall { MONERO_TransactionInfo_amount(txInfoPtr) },
                fee: nativeCall { MONERO_TransactionInfo_fee(txInfoPtr) },
                subaddrIndices: subaddrIndices,
                subaddrAccount: nativeCall { MONERO_TransactionInfo_subaddrAccount(txInfoPtr) },
                blockHeight: nativeCall { MONERO_TransactionInfo_blockHeight(txInfoPtr) },
                confirmations: nativeCall { MONERO_TransactionInfo_confirmations(txInfoPtr) },
                hash: hash,
                timestamp: Int(clamping: nativeCall { MONERO_TransactionInfo_timestamp(txInfoPtr) }),
                note: note,
                transfers: transfers
            )

            // All accounts' transactions are kept; scoping to the active account happens
            // at query time in storage.
            fetchedTransactions.append(transaction)
        }

        attachSelfSendOutputs(to: &fetchedTransactions, walletPointer: walletPointer)

        let transactions = fetchedTransactions.sorted(by: { $0.timestamp > $1.timestamp })
        globalEventQueue.async { [weak self] in
            self?.delegate?.transactionsDidChange(transactions: transactions)
        }

        // Biggest number of confirmations amoung unconfirmed (less than 10 blocks) transactions
        var biggestConfirmations: UInt64 = 0
        var hasUnconfirmedTransactions = false

        for transaction in fetchedTransactions {
            if transaction.confirmations >= Kit.confirmationsThreshold {
                continue
            }

            if transaction.confirmations > biggestConfirmations {
                biggestConfirmations = transaction.confirmations
                hasUnconfirmedTransactions = true
            }
        }

        if hasUnconfirmedTransactions, biggestConfirmations < Kit.confirmationsThreshold {
            let walletHeight = stateManager.walletHeight
            let height = walletHeight < biggestConfirmations ? walletHeight : walletHeight - biggestConfirmations
            walletListener.setLockedBalanceHeight(height: height)
        }
    }

    /// Attaches the outputs that the amount of a self-send without destinations is worked out
    /// from (SelfSendOutputs.attach, OutgoingTransaction.resolve). Runs on walletQueue.
    private func attachSelfSendOutputs(to transactions: inout [Transaction], walletPointer: UnsafeMutableRawPointer) {
        let error = SelfSendOutputs.attach(to: &transactions, cache: &selfSendOutputs) { hashes in
            var coins: [SelfSendOutputs.Coin] = []

            guard let coinsPtr = try nativeCall({ MONERO_Wallet_coins(walletPointer) }) else {
                throw MoneroCoreError.walletStatusError("Outputs are not available")
            }
            try nativeCall { MONERO_Coins_refresh(coinsPtr) }
            let count = try max(0, nativeCall { MONERO_Coins_count(coinsPtr) })

            for i in 0 ..< count {
                guard let coinPtr = try nativeCall({ MONERO_Coins_coin(coinsPtr, i) }),
                      let hash = try nativeString({ MONERO_CoinsInfo_hash(coinPtr) }), hashes.contains(hash)
                else { continue }

                try coins.append(SelfSendOutputs.Coin(
                    txHash: hash,
                    accountIndex: nativeCall { MONERO_CoinsInfo_subaddrAccount(coinPtr) },
                    output: Transaction.Output(
                        subaddressIndex: nativeCall { MONERO_CoinsInfo_subaddrIndex(coinPtr) },
                        amount: nativeCall { MONERO_CoinsInfo_amount(coinPtr) }
                    )
                ))
            }

            return coins
        }

        if let error {
            logger?.nativeError(error, context: "selfSendOutputs")
        }
    }

    private func stopCore() {
        let wp: UnsafeMutableRawPointer? = walletQueue.sync {
            let wp = walletPointer

            // The prepared transaction refers to the wallet: it is freed before the wallet is
            // closed, and its handle is unusable from here on.
            end(preparedSends.close())

            walletPointer = nil
            return wp
        }

        guard let wmp = walletManagerPointer, let wp else { return }
        // Store wallet before closing. MONERO_Wallet_store routes through
        // WalletImpl::store() which acquires LOCK_REFRESH(), ensuring the
        // C++ refresh thread has stopped before serializing. Calling
        // closeWallet with store=true would bypass this lock and race with
        // the refresh thread, crashing in wallet2::get_cache_file_data().
        storeWallet(walletPointer: wp)
        closeWallet(walletManagerPointer: wmp, walletPtr: wp)
    }

    /// The only place that starts the poll and the listener. Runs on walletQueue, where
    /// walletPointer is valid, and holds servicesStateLock from the check to the end of the start:
    /// the start either completes before stopWalletServicesAndDrain sets the flag, and is then
    /// drained, or does not happen. Nothing here waits for the state or listener queue.
    private func startServicesIfAllowed(walletPointer: UnsafeMutableRawPointer, withListener: Bool) {
        servicesStateLock.lock()
        defer { servicesStateLock.unlock() }

        guard !servicesStopped else { return }

        stateManager.start(walletPointer: walletPointer)

        guard withListener else { return }

        startListener(walletPointer: walletPointer)
    }

    /// Retries a listener start that failed (WalletListener.start does nothing when it runs). Runs
    /// on walletQueue, gated like startServicesIfAllowed. Not while idle: the services are then
    /// stopped on purpose until the daemon is reachable again.
    private func retryListenerIfAllowed(walletPointer: UnsafeMutableRawPointer) {
        servicesStateLock.lock()
        defer { servicesStateLock.unlock() }

        guard !servicesStopped else { return }
        if case .idle = stateManager.state { return }

        startListener(walletPointer: walletPointer)
    }

    // Only with servicesStateLock held.
    private func startListener(walletPointer: UnsafeMutableRawPointer) {
        walletListener.start(walletPointer: walletPointer) { [weak self] in
            // Refresh right away so an incoming (even unconfirmed) transaction surfaces
            // immediately; the state poll alone only refreshes when the sync state changes,
            // which can be a whole block time away.
            self?.refresh()
            self?.walletQueue.async { [weak self] in
                guard let self, let walletPointer = self.walletPointer else { return }
                startServicesIfAllowed(walletPointer: walletPointer, withListener: false)
            }
        }
    }

    // Must run on walletQueue.
    private func startWalletServices() {
        guard let walletPointer, areWalletServicesAllowed else { return }

        // Before the lock is taken in startServicesIfAllowed: the state callback must never run
        // while it is held.
        stateManager.set(state: .connecting(waiting: false))
        startServicesIfAllowed(walletPointer: walletPointer, withListener: true)
    }

    // Called on the state queue, so it must not wait for walletQueue.
    private func handleDaemonReachable() {
        walletQueue.async { [weak self] in
            guard let self else { return }

            // The daemon became unreachable again while this was waiting for the queue.
            if case .idle(daemonReachable: false) = state { return }

            if walletPointer == nil, let startError {
                // The wallet did not open: `.idle` would hide that and block a restart.
                stateManager.set(state: .notSynced(error: startError))
            } else {
                startWalletServices()
            }
        }
    }

    // Under servicesStateLock, so that retryListenerIfAllowed cannot check the state just before
    // this and start the listener just after. Both calls are non-blocking, and the lock order
    // (servicesStateLock, then the SyncStateManager lock) is kept.
    private func stopWalletServices() {
        servicesStateLock.lock()
        defer { servicesStateLock.unlock() }

        stateManager.stop()
        walletListener.stop()
    }

    // Draining variant for the paths that go on to close or store the wallet: waits until no
    // poll/listener tick is still inside the C API. Nothing can start again after the flag is
    // set, see startServicesIfAllowed. The flag's lock is released before draining, because the
    // callbacks being drained take it. Only safe from the lifecycle queue (the plain
    // stopWalletServices is also called from the reachability .idle handler, which runs on the
    // state queue and must not sync).
    private func stopWalletServicesAndDrain() {
        servicesStateLock.lock()
        servicesStopped = true
        servicesStateLock.unlock()

        walletListener.stopAndDrain()
        stateManager.stopAndDrain()
    }

    private var areWalletServicesAllowed: Bool {
        servicesStateLock.lock()
        defer { servicesStateLock.unlock() }
        return !servicesStopped
    }

    private func allowWalletServices() {
        servicesStateLock.lock()
        servicesStopped = false
        servicesStateLock.unlock()
    }

    func start() throws {
        allowWalletServices()
        stateManager.validateReachable()

        let isOpen: Bool = walletQueue.sync {
            startError = nil
            return walletPointer != nil
        }

        if !isOpen {
            try openWallet()
        }

        walletQueue.sync { startWalletServices() }
    }

    func stop() {
        stopWalletServicesAndDrain()
        stopCore()
    }

    func pause() {
        stopWalletServicesAndDrain()

        walletQueue.sync { [weak self] in
            guard let self, let walletPtr = walletPointer else { return }
            attempt("pauseRefresh") {
                try nativeCall { MONERO_Wallet_pauseRefresh(walletPtr) }
            }
            storeWallet(walletPointer: walletPtr)
        }
    }

    func resume() {
        walletQueue.sync {
            guard let walletPtr = walletPointer else { return }

            allowWalletServices()

            // While the daemon is unreachable the services stay stopped; handleDaemonReachable
            // starts them when it is reachable again.
            if case .idle(daemonReachable: false) = state { return }

            attempt("startRefresh") {
                try nativeCall { MONERO_Wallet_startRefresh(walletPtr) }
            }
            startWalletServices()
        }
    }

    /// Reads balance, addresses, transactions and accounts, then stores the wallet file.
    ///
    /// A send that waits for walletQueue goes first: a refresh that finds one waiting queues
    /// itself again behind it, before it starts and again before the store (which waits for the
    /// background refresh thread and writes the whole wallet cache). Nothing is skipped, the
    /// refresh that runs after the send reads and stores everything. The store that follows a
    /// broadcast is not left to this: see `storeAfterCommit`.
    func refresh() {
        walletQueue.async { [weak self] in
            guard let self, let walletPtr = walletPointer else { return }

            if sendGate.isSendWaiting {
                refresh()
                return
            }

            let account = account
            attempt("updateBalance") { try self.updateBalance(walletPointer: walletPtr, account: account) }
            attempt("updateSubaddresses") { try self.updateSubaddresses(walletPointer: walletPtr, account: account) }
            attempt("updateTransactions") { try self.updateTransactions(walletPointer: walletPtr) }
            attempt("updateAccounts") { try self.updateAccounts(walletPointer: walletPtr) }

            if sendGate.isSendWaiting {
                refresh()
                return
            }

            storeWallet(walletPointer: walletPtr)
            retryListenerIfAllowed(walletPointer: walletPtr)
        }
    }

    /// The caller refreshes afterwards.
    /// Compare-and-set: false, and nothing changed, when the account is already active. Two
    /// concurrent switches to the same account then do the switch work only once.
    func setActiveAccount(_ index: UInt32) -> Bool {
        accountLock.lock()
        defer { accountLock.unlock() }

        guard _account != index else { return false }
        _account = index
        return true
    }

    func createAccount(label: String?) throws -> AccountInfo {
        try walletQueue.sync {
            guard let walletPtr = walletPointer else {
                throw MoneroCoreError.walletNotInitialized
            }

            try nativeCall { MONERO_Wallet_addSubaddressAccount(walletPtr, label ?? "") }
            let accountsCount = try UInt32(clamping: nativeCall { MONERO_Wallet_numSubaddressAccounts(walletPtr) })
            guard accountsCount > 0 else {
                throw MoneroCoreError.walletStatusError("No accounts in the wallet")
            }
            let newIndex = accountsCount - 1
            storeWallet(walletPointer: walletPtr)
            attempt("updateAccounts") { try updateAccounts(walletPointer: walletPtr) }

            return AccountInfo(index: newIndex, label: label, balance: BalanceInfo(all: 0, unlocked: 0))
        }
    }

    func setAccountLabel(accountIndex: UInt32, label: String) throws {
        try walletQueue.sync {
            guard let walletPtr = walletPointer else {
                throw MoneroCoreError.walletNotInitialized
            }

            // Account labels are the (account, 0) subaddress label, persisted in the wallet cache.
            try nativeCall { MONERO_Wallet_setSubaddressLabel(walletPtr, accountIndex, 0, label) }
            storeWallet(walletPointer: walletPtr)
            attempt("updateAccounts") { try updateAccounts(walletPointer: walletPtr) }
        }
    }

    func setConnectingState(waiting: Bool) {
        stateManager.set(state: .connecting(waiting: waiting))
    }

    func setStartError(_ error: Error) {
        // Shown to the user: the fixed text of the kit's own errors, otherwise the sanitised
        // description. Storage and file errors carry SQL and paths, and paths hold the wallet id.
        let text = error is MoneroCoreError || error is MoneroKitError ? error.localizedDescription : SanitizedError.description(of: error)
        let startError = WalletStateError.startError(text)
        walletQueue.sync { self.startError = startError }
        stateManager.set(state: .notSynced(error: startError))
    }

    // On walletQueue so it cannot race stopCore, which nils the pointer under the same
    // queue before closing the wallet: callers run on the global event queue (delegate
    // callbacks generating extra addresses), which the close-path drains do not cover.
    // The completion runs on the global event queue; "" when the wallet is not open.
    func address(index: Int, account: UInt32, completion: @escaping (Result<String, Error>) -> Void) {
        walletQueue.async { [weak self] in
            guard let self else { return }

            let result: Result<String, Error>
            if let walletPtr = walletPointer {
                result = Result { try nativeString { MONERO_Wallet_address(walletPtr, UInt64(account), UInt64(clamping: index)) } ?? "" }
            } else {
                result = .success("")
            }

            globalEventQueue.async {
                completion(result)
            }
        }
    }

    struct SendResult {
        let txHashes: [String]
        let txKeys: [String]
        let recipientAddress: String
    }

    // Enumerates the wallet's outputs for the current account. Coins::refresh acquires the
    // wallet2 mutex, which the background refresh thread can hold for seconds - never call
    // from the main thread.
    private func fetchOutputs(walletPointer: UnsafeMutableRawPointer, account: UInt32, includeSpent: Bool) throws -> [(output: UnspentOutput, spent: Bool)] {
        guard let coinsPtr = try nativeCall({ MONERO_Wallet_coins(walletPointer) }) else {
            throw MoneroCoreError.walletStatusError("Outputs are not available")
        }
        try nativeCall { MONERO_Coins_refresh(coinsPtr) }

        var outputs: [(UnspentOutput, Bool)] = []
        let count = try max(0, nativeCall { MONERO_Coins_count(coinsPtr) })

        for i in 0 ..< count {
            guard let coinPtr = try nativeCall({ MONERO_Coins_coin(coinsPtr, i) }) else { continue }

            let spent = try nativeCall { MONERO_CoinsInfo_spent(coinPtr) }
            guard includeSpent || !spent else { continue }

            let accountIndex = try nativeCall { MONERO_CoinsInfo_subaddrAccount(coinPtr) }
            guard accountIndex == account,
                  try nativeCall({ MONERO_CoinsInfo_keyImageKnown(coinPtr) }),
                  let keyImage = try nativeString({ MONERO_CoinsInfo_keyImage(coinPtr) }), !keyImage.isEmpty
            else { continue }

            let output = try UnspentOutput(
                keyImage: keyImage,
                txHash: nativeString { MONERO_CoinsInfo_hash(coinPtr) } ?? "",
                amount: nativeCall { MONERO_CoinsInfo_amount(coinPtr) },
                accountIndex: accountIndex,
                subaddressIndex: nativeCall { MONERO_CoinsInfo_subaddrIndex(coinPtr) },
                blockHeight: nativeCall { MONERO_CoinsInfo_blockHeight(coinPtr) },
                frozen: nativeCall { MONERO_CoinsInfo_frozen(coinPtr) },
                unlocked: nativeCall { MONERO_CoinsInfo_unlocked(coinPtr) }
            )

            outputs.append((output, spent))
        }

        return outputs
    }

    func unspentOutputs() throws -> [UnspentOutput] {
        try walletQueue.sync {
            guard let walletPtr = walletPointer else {
                throw MoneroCoreError.walletNotInitialized
            }

            return try fetchOutputs(walletPointer: walletPtr, account: account, includeSpent: false).map(\.output)
        }
    }

    // The count only: key images, hashes and amounts identify the wallet's outputs.
    private func logOutputs(_ label: String, _ outputs: [UnspentOutput]) {
        logger?.info("\(label): \(outputs.count)")
    }

    /// Returns the sum of the selected outputs, nil when it does not fit into UInt64.
    private func validateSelection(keyImages: [String], among outputs: [UnspentOutput], amount: SendAmount) throws -> UInt64? {
        let outputsByKeyImage = Dictionary(outputs.map { ($0.keyImage, $0) }, uniquingKeysWith: { first, _ in first })
        var selectedAmounts: [String: UInt64] = [:]

        for keyImage in keyImages {
            guard let output = outputsByKeyImage[keyImage] else {
                throw MoneroCoreError.invalidSelectedInputs("A selected output is unknown or spent")
            }
            guard output.unlocked else {
                throw MoneroCoreError.invalidSelectedInputs("A selected output is still locked")
            }
            guard !output.frozen else {
                throw MoneroCoreError.invalidSelectedInputs("A selected output is frozen")
            }
            selectedAmounts[keyImage] = output.amount
        }

        let selectedSum = safeSum(Array(selectedAmounts.values))
        let amount = try amount.resolvedValue() // 0 for .all

        if let selectedSum, amount > selectedSum {
            throw MoneroCoreError.insufficientFunds("Selected outputs hold \(selectedSum), sent amount \(amount)")
        }

        return selectedSum
    }

    // MARK: - Sending

    /// A built transaction that waits for its commit. Created, used and freed on walletQueue.
    private struct BuiltTransaction {
        let pointer: UnsafeMutableRawPointer
        /// The wallet that built it: it is freed through this wallet, before the wallet is closed.
        let walletPointer: UnsafeMutableRawPointer
        let account: UInt32
        let result: SendResult
        let memo: String?
        let transactionCount: Int
        let snapshot: PreparedSendFreshness.Snapshot
    }

    // iOS never sets a proxy (initDaemon); the reconnect below must pass the same one.
    private static let daemonProxy = ""

    /// Runs a send step on walletQueue, ahead of the refreshes queued there (see `refresh`), and
    /// logs how long it waited for the queue.
    private func sendSync<T>(_ step: String, _ body: () throws -> T) rethrows -> T {
        let enqueued = PreparedSendFreshness.now()
        sendGate.enter()

        return try walletQueue.sync {
            sendGate.leave()
            logger?.info("Send timing: \(step) queue wait \(elapsedMilliseconds(since: enqueued)) ms")
            return try body()
        }
    }

    // Must run on walletQueue, with the wallet that created the transaction still open.
    private func dispose(transaction: UnsafeMutableRawPointer, walletPointer: UnsafeMutableRawPointer) {
        attempt("disposeTransaction") {
            try nativeCall { MONERO_Wallet_disposeTransaction(walletPointer, transaction) }
        }
    }

    private func freshnessSnapshot(walletPointer: UnsafeMutableRawPointer, account: UInt32) throws -> PreparedSendFreshness.Snapshot {
        try PreparedSendFreshness.Snapshot(
            unlockedBalance: nativeCall { MONERO_Wallet_unlockedBalance(walletPointer, account) },
            walletHeight: nativeCall { MONERO_Wallet_blockChainHeight(walletPointer) },
            time: PreparedSendFreshness.now()
        )
    }

    /// Builds and signs the transaction and keeps it for `commit(prepared:)`. It replaces the
    /// transaction prepared before, which ends here even when this build fails.
    func prepare(to address: String, amount: SendAmount, priority: SendPriority, memo: String?, selectedKeyImages: [String]?) throws -> PreparedSend {
        try sendSync("prepare") {
            try _prepare(to: address, amount: amount, priority: priority, memo: memo, selectedKeyImages: selectedKeyImages)
        }
    }

    /// Broadcasts the transaction built by `prepare`, without building it again.
    /// `beforeCommit` gets the transaction ids and keys before the commit, so that a send that
    /// fails ambiguously still keeps its payment proof. It runs on walletQueue.
    func commit(prepared: PreparedSend, beforeCommit: (SendResult) -> Void) throws -> [String] {
        try sendSync("commit") {
            try _commit(id: prepared.id, oneStep: false, beforeCommit: beforeCommit)
        }
    }

    /// Frees the prepared transaction. Does not wait for the wallet queue.
    func discard(prepared: PreparedSend) {
        walletQueue.async { [weak self] in
            guard let self else { return }
            end(preparedSends.discard(id: prepared.id))
        }
    }

    /// Build and commit in one step on walletQueue, so nothing can come between them.
    func send(to address: String, amount: SendAmount, priority: SendPriority = .default, memo: String? = nil, selectedKeyImages: [String]? = nil, beforeCommit: (SendResult) -> Void) throws -> [String] {
        try sendSync("send") {
            let prepared = try _prepare(to: address, amount: amount, priority: priority, memo: memo, selectedKeyImages: selectedKeyImages)

            // The build turns the background refresh on again when it is done, and the commit
            // would then wait for that refresh's node request. The commit comes right away here,
            // so the refresh stays off until the commit turns it on again.
            if let walletPtr = walletPointer {
                attempt("pauseRefresh") {
                    try nativeCall { MONERO_Wallet_pauseRefresh(walletPtr) }
                }
            }
            defer {
                // For the paths that did not reach the native commit.
                if let walletPtr = walletPointer {
                    startBackgroundRefresh(walletPointer: walletPtr)
                }
            }

            do {
                return try _commit(id: prepared.id, oneStep: true, beforeCommit: beforeCommit)
            } catch let error as PreparedSendError {
                // A node that refused the transaction: as before, not reported as "not sent".
                // The other cases are not reachable for a transaction built a moment ago on this
                // queue, and the cautious answer is right for them as well.
                logger?.info("Send: not accepted (\(error))")
                throw MoneroCoreError.transactionCommitFailed(Self.maybeSentMessage)
            }
        }
    }

    // Must run on walletQueue.
    private func _prepare(to address: String, amount: SendAmount, priority: SendPriority, memo: String?, selectedKeyImages: [String]?) throws -> PreparedSend {
        guard let walletPtr = walletPointer else {
            throw MoneroCoreError.walletNotInitialized
        }

        // One prepared transaction at a time: two of them could spend the same outputs.
        end(preparedSends.supersede())

        // One account for the whole send, even when the active account is switched meanwhile.
        let account = account

        var selectedSum: UInt64?
        var preferredInputs = ""

        // The outputs are read only for a selection: the read takes the wallet2 mutex and walks
        // every output of the wallet.
        if let selectedKeyImages {
            // An explicitly empty selection must fail, not silently fall back to letting
            // the wallet pick whatever inputs it likes.
            guard !selectedKeyImages.isEmpty else {
                throw MoneroCoreError.invalidSelectedInputs("No outputs selected")
            }

            let outputs = try fetchOutputs(walletPointer: walletPtr, account: account, includeSpent: false).map(\.output)
            logOutputs("UTXOs available before send", outputs)

            selectedSum = try validateSelection(keyImages: selectedKeyImages, among: outputs, amount: amount)
            logOutputs("UTXOs selected for send", outputs.filter { selectedKeyImages.contains($0.keyImage) })

            preferredInputs = selectedKeyImages.joined(separator: ",")
        }

        let plan = try SendPlan.resolve(amount: amount, selectedSum: selectedSum)

        let buildStart = PreparedSendFreshness.now()
        let txPtr = try build(walletPointer: walletPtr, address: address, nativeAmount: plan.nativeAmount, priority: priority, account: account, preferredInputs: preferredInputs)

        let built: BuiltTransaction
        let prepared: PreparedSend
        do {
            guard let txIds = try nativeString({ MONERO_PendingTransaction_txid(txPtr, "|") }), !txIds.isEmpty else {
                throw MoneroCoreError.transactionSendFailed("Failed to get transaction ID from pending transaction")
            }
            let txKeys = try nativeString { MONERO_PendingTransaction_txKey(txPtr, "|") } ?? ""
            let txHashes = txIds.split(separator: "|").map { String($0) }
            let transactionCount = try max(txHashes.count, Int(clamping: nativeCall { MONERO_PendingTransaction_txCount(txPtr) }))

            built = try BuiltTransaction(
                pointer: txPtr,
                walletPointer: walletPtr,
                account: account,
                result: SendResult(txHashes: txHashes, txKeys: txKeys.split(separator: "|").map { String($0) }, recipientAddress: address),
                memo: memo,
                transactionCount: transactionCount,
                snapshot: freshnessSnapshot(walletPointer: walletPtr, account: account)
            )
            prepared = try PreparedSend(
                id: UUID(),
                amount: nativeCall { MONERO_PendingTransaction_amount(txPtr) },
                fee: nativeCall { MONERO_PendingTransaction_fee(txPtr) },
                transactionCount: transactionCount,
                txHashes: txHashes,
                isSweep: plan.isSweep
            )
        } catch {
            dispose(transaction: txPtr, walletPointer: walletPtr)
            throw error
        }

        // Nothing is prepared at this point (superseded above), so nothing is returned to free.
        end(preparedSends.put(id: prepared.id, payload: built))

        logger?.info("Send timing: build \(elapsedMilliseconds(since: buildStart)) ms, transactions: \(prepared.transactionCount)")

        return prepared
    }

    /// Returns a built transaction with status OK; every other one is freed here.
    /// A node that stopped answering is noticed only here, by the first request of the build.
    /// One reconnect (`reconnect`) and one more build, as monero-kit-android does.
    private func build(walletPointer walletPtr: UnsafeMutableRawPointer, address: String, nativeAmount: UInt64, priority: SendPriority, account: UInt32, preferredInputs: String) throws -> UnsafeMutableRawPointer {
        var reconnected = false

        while true {
            let pendingTxPtr = try nativeCall {
                MONERO_Wallet_createTransaction(walletPtr, address, "", nativeAmount, 0, Int32(priority.rawValue), account, preferredInputs, ",")
            }
            guard let txPtr = pendingTxPtr else {
                throw MoneroCoreError.transactionSendFailed("The transaction could not be created")
            }

            let failure: String?
            do {
                let status = try nativeCall { MONERO_PendingTransaction_status(txPtr) }
                failure = try status == 0 ? nil : (nativeString { MONERO_PendingTransaction_errorString(txPtr) } ?? "")
            } catch {
                dispose(transaction: txPtr, walletPointer: walletPtr)
                throw error
            }

            guard let failure else {
                return txPtr
            }
            dispose(transaction: txPtr, walletPointer: walletPtr)

            guard DaemonError.matches(failure) else {
                // Only the balance is taken from the native message.
                throw MoneroCoreError.match(failure) ?? MoneroCoreError.transactionSendFailed("The transaction could not be created")
            }
            guard !reconnected else {
                throw MoneroCoreError.transactionSendFailed("The node is not responding")
            }
            reconnected = true

            logger?.warning("Send: the node did not answer, reconnecting and building again")
            guard try reconnect(walletPointer: walletPtr, beforeBroadcast: false) else {
                throw MoneroCoreError.transactionSendFailed("The node is unreachable")
            }
        }
    }

    // Must run on walletQueue. `oneStep`: called by `send` right after the build.
    private func _commit(id: UUID, oneStep: Bool, beforeCommit: (SendResult) -> Void) throws -> [String] {
        let built: BuiltTransaction
        let isRetry: Bool
        switch try preparedSends.startCommit(id: id) {
        case let .alreadySent(txHashes):
            // A second commit of a transaction that went out (a double slide): the same answer.
            return txHashes
        case let .broadcast(payload, retry):
            built = payload
            isRetry = retry
        }

        guard let walletPtr = walletPointer, walletPtr == built.walletPointer else {
            // Not reachable: closing the wallet empties the slot first (stopCore). The native
            // object belongs to a closed wallet and is not touched.
            _ = preparedSends.finishNotSent(id: id, reason: .outcomeUnknown)
            throw PreparedSendError.outcomeUnknown
        }

        // A snapshot that cannot be read does not stop the send: the node has the last word.
        var current: PreparedSendFreshness.Snapshot?
        attempt("freshnessSnapshot") {
            current = try freshnessSnapshot(walletPointer: walletPtr, account: built.account)
        }
        let age = current.map { $0.time - built.snapshot.time }
        let plan = CommitPlan.make(oneStep: oneStep, isRetry: isRetry, age: age)

        if let age {
            logger?.info("Send timing: prepared transaction age \(Int(max(0, age * 1000).rounded())) ms\(isRetry ? ", retry" : "")")
        }

        if plan.checkFreshness, let current, let reason = PreparedSendFreshness.staleReason(prepared: built.snapshot, current: current) {
            end(preparedSends.finishNotSent(id: id, reason: reason))
            logger?.info("Send: the prepared transaction is stale (\(reason)), nothing sent")
            throw reason
        }

        // The earlier, unclear commit did send it, and the wallet has it by now: broadcasting it
        // again would add a second, pending entry for a transaction that is already mined.
        if plan.checkAlreadyKnown, walletKnows(txHashes: built.result.txHashes, walletPointer: walletPtr) {
            logger?.info("Send: the wallet already has the transaction, not broadcast again")
            return finishSent(built, id: id, walletPointer: walletPtr)
        }

        if plan.reconnectFirst {
            var connected = false
            attempt("reconnect") { connected = try reconnect(walletPointer: walletPtr, beforeBroadcast: true) }
            guard connected else {
                // The prepared transaction stays: the same one can be committed again.
                logger?.info("Send: the node is unreachable, nothing broadcast")
                throw CommitPlan.reconnectFailure(isRetry: isRetry)
            }
        }

        beforeCommit(built.result)

        var result = broadcast(built)

        // Sending the same transaction again cannot pay twice, and the node takes one it already
        // has. So an unclear outcome (most often a socket that died since the last request) is
        // settled by one more try on a new connection.
        if result.canRetry {
            var connected = false
            attempt("reconnect") { connected = try reconnect(walletPointer: walletPtr, beforeBroadcast: true) }
            if connected {
                logger?.info("Send: unclear outcome, broadcasting the same transaction again")
                result = broadcast(built)
            }
        }

        // A part of it may be out: stored now, ahead of the refresh that shows whatever was sent.
        if result != .sent, result.storesWallet {
            storeAfterCommit()
        }

        switch result {
        case .sent:
            return finishSent(built, id: id, walletPointer: walletPtr)

        case .inputsSpent:
            end(preparedSends.finishNotSent(id: id, reason: .inputsAlreadySpent))
            // Shows the transaction that spent them, if the wallet can see it.
            refresh()
            throw PreparedSendError.inputsAlreadySpent

        case .rejected:
            end(preparedSends.finishNotSent(id: id, reason: .rejectedByNode))
            refresh()
            throw PreparedSendError.rejectedByNode

        case .unclear:
            preparedSends.markUnclear(id: id)
            if oneStep {
                // `send` gives the caller no handle to commit again.
                end(preparedSends.finishNotSent(id: id, reason: .outcomeUnknown))
            }
            refresh()
            throw MoneroCoreError.transactionCommitFailed(Self.maybeSentMessage)
        }
    }

    /// One native commit. Never throws: a native exception may come after the relay.
    private func broadcast(_ built: BuiltTransaction) -> CommitResult {
        let commitStart = PreparedSendFreshness.now()
        var result = CommitResult.unclear

        do {
            let committed = try nativeCall { MONERO_PendingTransaction_commit(built.pointer, "", false) }
            let remaining = try Int(clamping: nativeCall { MONERO_PendingTransaction_txCount(built.pointer) })
            let errorText = try committed ? "" : (nativeString { MONERO_PendingTransaction_errorString(built.pointer) } ?? "")
            result = CommitResult.classify(commitReturned: committed, errorText: errorText, remaining: remaining, total: built.transactionCount)
        } catch {
            logger?.nativeError(error, context: "commit")
        }

        // The native commit turns the refresh on when it returns; a native exception skips that.
        startBackgroundRefresh(walletPointer: built.walletPointer)

        logger?.info("Send timing: commit \(elapsedMilliseconds(since: commitStart)) ms, \(result)")
        return result
    }

    /// The transaction is sent: nothing here may throw. Must run on walletQueue.
    private func finishSent(_ built: BuiltTransaction, id: UUID, walletPointer walletPtr: UnsafeMutableRawPointer) -> [String] {
        let txHashes = built.result.txHashes
        end(preparedSends.finishSent(id: id, txHashes: txHashes))

        if let memo = built.memo {
            for txId in txHashes {
                attempt("setUserNote") {
                    _ = try nativeCall { MONERO_Wallet_setUserNote(walletPtr, txId, memo) }
                }
            }
        }

        startServicesIfAllowed(walletPointer: walletPtr, withListener: false)

        // The wallet file first, then balance and transactions. Both are queued, so the caller
        // has the result of the send before the wallet is stored.
        storeAfterCommit()
        refresh()

        return txHashes
    }

    /// Stores the wallet file in its own block on walletQueue. Unlike a refresh it does not let
    /// a waiting send go first: until it has run, the wallet file has no record of the spend.
    private func storeAfterCommit() {
        walletQueue.async { [weak self] in
            guard let self, let walletPtr = walletPointer else { return }

            let storeStart = PreparedSendFreshness.now()
            storeWallet(walletPointer: walletPtr)
            logger?.info("Send timing: store after commit \(elapsedMilliseconds(since: storeStart)) ms")
        }
    }

    /// True when the wallet's history has every one of the transactions, none of them failed.
    /// False when that cannot be read. Must run on walletQueue.
    private func walletKnows(txHashes: [String], walletPointer: UnsafeMutableRawPointer) -> Bool {
        guard !txHashes.isEmpty else { return false }

        var known = false
        attempt("walletKnows") {
            guard let historyPtr = try nativeCall({ MONERO_Wallet_history(walletPointer) }) else { return }
            try nativeCall { MONERO_TransactionHistory_refresh(historyPtr) }

            for txHash in txHashes {
                guard let txInfoPtr = try nativeCall({ MONERO_TransactionHistory_transactionById(historyPtr, txHash) }),
                      try !nativeCall({ MONERO_TransactionInfo_isFailed(txInfoPtr) })
                else { return }
            }
            known = true
        }
        return known
    }

    /// Frees a prepared transaction that the slot has ended. Must run on walletQueue.
    private func end(_ built: BuiltTransaction?) {
        guard let built else { return }
        dispose(transaction: built.pointer, walletPointer: built.walletPointer)
    }

    /// Closes the connection to the node and opens a new one. False when the node cannot be
    /// reached. epee does not mark a socket closed when the server closes it, so the connection
    /// check alone would go on using a dead one; setting the proxy the wallet was opened with is
    /// the one exposed call that disconnects the HTTP client, and the check then connects again
    /// and drops the request caches (as monero-kit-android does).
    ///
    /// The background refresh is off while the client is disconnected. It is turned on again on
    /// every way out, a thrown native exception included, except when the node was reached and
    /// `beforeBroadcast` is set: the broadcast follows at once, would wait for the request of a
    /// refresh started here, and turns the refresh on itself (`broadcast`).
    private func reconnect(walletPointer walletPtr: UnsafeMutableRawPointer, beforeBroadcast: Bool) throws -> Bool {
        let reconnectStart = PreparedSendFreshness.now()
        var connected = false

        try nativeCall { MONERO_Wallet_pauseRefresh(walletPtr) }
        defer {
            if !(connected && beforeBroadcast) {
                startBackgroundRefresh(walletPointer: walletPtr)
            }
        }

        _ = try nativeCall { MONERO_Wallet_setProxy(walletPtr, Self.daemonProxy) }
        connected = try nativeCall { MONERO_Wallet_connected(walletPtr) } == WalletConnectionStatus_Connected

        logger?.info("Send timing: reconnect \(elapsedMilliseconds(since: reconnectStart)) ms, \(connected ? "connected" : "not connected")")
        return connected
    }

    // Does nothing when the refresh is on.
    private func startBackgroundRefresh(walletPointer walletPtr: UnsafeMutableRawPointer) {
        attempt("startRefresh") {
            try nativeCall { MONERO_Wallet_startRefresh(walletPtr) }
        }
    }

    static let maybeSentMessage = "The transaction may have been sent. Check the transaction list before sending again."

    func estimateFee(address: String, amount: SendAmount, priority: SendPriority = .default) throws -> UInt64 {
        try walletQueue.sync {
            try _estimateFee(address: address, amount: amount, priority: priority)
        }
    }

    private func _estimateFee(address: String, amount: SendAmount, priority: SendPriority) throws -> UInt64 {
        guard let walletPtr = walletPointer else {
            throw MoneroCoreError.walletNotInitialized
        }

        let amount = try String(amount.resolvedValue())
        let fee = try nativeCall {
            MONERO_Wallet_estimateTransactionFee(walletPtr, address, "", amount, "", Int32(priority.rawValue))
        }
        let error = try nativeString { MONERO_Wallet_errorString(walletPtr) } ?? ""
        if !error.isEmpty, error != "No error" {
            throw MoneroCoreError.match(error) ?? MoneroCoreError.transactionEstimationFailed("The fee could not be estimated")
        }
        return fee
    }

    struct Transaction {
        public enum Direction: Int32 {
            case `in` = 0
            case out = 1
        }

        let direction: Direction
        let isPending: Bool
        let isFailed: Bool
        let amount: Int64
        let fee: UInt64
        let subaddrIndices: [Int]
        let subaddrAccount: UInt32
        let blockHeight: UInt64
        let confirmations: UInt64
        let hash: String
        let timestamp: Int
        let note: String?
        let transfers: [Transfer]
        // Set only for a confirmed outgoing entry with amount 0 and no transfers: the outputs
        // the transaction created in its own account, the change included.
        var ownOutputs: [Output] = []

        struct Transfer: Equatable {
            let amount: UInt64
            let address: String
        }

        struct Output: Equatable {
            let subaddressIndex: UInt32
            let amount: UInt64
        }
    }

    struct SubAddress {
        let address: String
        let index: Int
        let accountIndex: UInt32
    }

    struct Balance: Equatable {
        // CRITICAL: Use UInt64 to prevent integer overflow on 32-bit systems
        // or for very large balances (> 2^63 piconero = ~9.2 million XMR)
        let all: UInt64
        let unlocked: UInt64

        static func == (lhs: Balance, rhs: Balance) -> Bool {
            lhs.all == rhs.all && lhs.unlocked == rhs.unlocked
        }
    }
}

extension MoneroCore {
    private static func resolveMnemonic(mnemonic: MoneroWallet) throws -> (String, String) {
        let resolvedSeedPhrase: String
        let resolvedPassphrase: String

        switch mnemonic {
        case let .bip39(mnemonic, passphrase):
            resolvedSeedPhrase = try legacySeedFromBip39(mnemonic: mnemonic, passphrase: passphrase)
            resolvedPassphrase = ""

        case let .legacy(mnemonic, passphrase):
            resolvedSeedPhrase = mnemonic.joined(separator: " ").decomposedStringWithCompatibilityMapping
            resolvedPassphrase = passphrase

        case let .polyseed(mnemonic, passphrase):
            resolvedSeedPhrase = mnemonic.joined(separator: " ").decomposedStringWithCompatibilityMapping
            resolvedPassphrase = passphrase

        case .watch:
            resolvedSeedPhrase = ""
            resolvedPassphrase = ""
        }

        return (resolvedSeedPhrase, resolvedPassphrase)
    }

    static func isValid(address: String, networkType: NetworkType) -> Bool {
        // An address that cannot be checked is not valid.
        (try? nativeCall { MONERO_Wallet_addressValid(address, networkType.rawValue) }) ?? false
    }

    static func isValid(viewKey: String, address: String, isViewKey: Bool, networkType: NetworkType) -> Bool {
        (try? nativeCall { MONERO_Wallet_keyValid(viewKey, address, isViewKey, networkType.rawValue) }) ?? false
    }

    static func key(wallet: MoneroWallet, privateKey: Bool = false, spendKey: Bool = false) throws -> String? {
        switch wallet {
        case .bip39, .legacy, .polyseed:
            let (resolvedSeedPhrase, resolvedPassphrase) = try resolveMnemonic(mnemonic: wallet)

            guard !resolvedSeedPhrase.isEmpty else {
                return nil
            }

            return try nativeString {
                MONERO_Wallet_generateKey(resolvedSeedPhrase, resolvedPassphrase, privateKey, spendKey)
            }

        case let .watch(_, viewKey):
            if privateKey, !spendKey {
                return viewKey
            } else {
                return ""
            }
        }
    }

    static func address(wallet: MoneroWallet, account: UInt32, index: UInt32, networkType: NetworkType) throws -> String {
        switch wallet {
        case .bip39, .legacy, .polyseed:
            let (resolvedSeedPhrase, resolvedPassphrase) = try resolveMnemonic(mnemonic: wallet)

            let testnet = networkType != .mainnet
            return try nativeString {
                MONERO_Wallet_generateAddress(resolvedSeedPhrase, resolvedPassphrase, account, index, testnet)
            } ?? ""

        case let .watch(address, _):
            if account == 0, index == 0 {
                return address
            } else {
                return ""
            }
        }
    }
}

protocol MoneroCoreDelegate: AnyObject {
    func balanceDidChange(balance: MoneroCore.Balance, account: UInt32)
    func transactionsDidChange(transactions: [MoneroCore.Transaction])
    func subAddresssesDidChange(subAddresses: [MoneroCore.SubAddress], account: UInt32)
    func accountsDidChange(accounts: [AccountInfo])
    func walletStateDidChange(state: WalletState)
}
