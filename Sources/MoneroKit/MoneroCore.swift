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

    func refresh() {
        walletQueue.async { [weak self] in
            guard let self, let walletPtr = walletPointer else { return }
            let account = account
            attempt("updateBalance") { try self.updateBalance(walletPointer: walletPtr, account: account) }
            attempt("updateSubaddresses") { try self.updateSubaddresses(walletPointer: walletPtr, account: account) }
            attempt("updateTransactions") { try self.updateTransactions(walletPointer: walletPtr) }
            attempt("updateAccounts") { try self.updateAccounts(walletPointer: walletPtr) }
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

    // Serialized on walletQueue: coin/history refreshes must not run concurrently with a
    // polling refresh, and the pointer read must not race stopCore, which nils it under
    // the same queue before closing the wallet.
    /// `beforeCommit` gets the transaction ids and keys before the commit, so that a send that
    /// fails ambiguously still keeps its payment proof. It runs on walletQueue.
    func send(to address: String, amount: SendAmount, priority: SendPriority = .default, memo: String? = nil, selectedKeyImages: [String]? = nil, beforeCommit: (SendResult) -> Void) throws -> SendResult {
        try walletQueue.sync {
            try _send(to: address, amount: amount, priority: priority, memo: memo, selectedKeyImages: selectedKeyImages, beforeCommit: beforeCommit)
        }
    }

    private func _send(to address: String, amount: SendAmount, priority: SendPriority, memo: String?, selectedKeyImages: [String]?, beforeCommit: (SendResult) -> Void) throws -> SendResult {
        guard let walletPtr = walletPointer else {
            throw MoneroCoreError.walletNotInitialized
        }

        // 0 means "send everything" for the bridge; resolvedValue() returns it only for .all.
        var nativeAmount = try amount.resolvedValue()

        // One account for the whole send, even when the active account is switched meanwhile.
        let account = account

        // The candidate set before the send, so the post-commit diff below can show which
        // outputs wallet2 actually consumed.
        let outputsBefore = try fetchOutputs(walletPointer: walletPtr, account: account, includeSpent: false).map(\.output)
        logOutputs("UTXOs available before send", outputsBefore)

        var preferredInputs = ""

        if let selectedKeyImages {
            // An explicitly empty selection must fail, not silently fall back to letting
            // the wallet pick whatever inputs it likes.
            guard !selectedKeyImages.isEmpty else {
                throw MoneroCoreError.invalidSelectedInputs("No outputs selected")
            }

            let selectedSum = try validateSelection(keyImages: selectedKeyImages, among: outputsBefore, amount: amount)

            let selected = outputsBefore.filter { selectedKeyImages.contains($0.keyImage) }
            logOutputs("UTXOs selected for send", selected)

            // Spending the exact sum of the selection is a sweep of those outputs: the fee
            // must come out of the amount, which only create_transactions_all supports.
            if let selectedSum, nativeAmount == selectedSum {
                nativeAmount = 0
            }

            preferredInputs = selectedKeyImages.joined(separator: ",")
        }

        let pendingTxPtr = try nativeCall {
            MONERO_Wallet_createTransaction(walletPtr, address, "", nativeAmount, 0, Int32(priority.rawValue), account, preferredInputs, ",")
        }

        guard let txPtr = pendingTxPtr else {
            throw MoneroCoreError.transactionSendFailed("The transaction could not be created")
        }

        // On every path below, sent or not: wallet2 keeps the object until it is disposed.
        defer {
            attempt("disposeTransaction") {
                try nativeCall { MONERO_Wallet_disposeTransaction(walletPtr, txPtr) }
            }
        }

        let status = try nativeCall { MONERO_PendingTransaction_status(txPtr) }
        guard status == 0 else {
            let error = try nativeString { MONERO_PendingTransaction_errorString(txPtr) } ?? ""
            // Only the balance is taken from the native message.
            throw MoneroCoreError.match(error) ?? MoneroCoreError.transactionSendFailed("The transaction could not be created")
        }

        guard let txIds = try nativeString({ MONERO_PendingTransaction_txid(txPtr, "|") }), !txIds.isEmpty else {
            throw MoneroCoreError.transactionSendFailed("Failed to get transaction ID from pending transaction")
        }
        let txKeys = try nativeString { MONERO_PendingTransaction_txKey(txPtr, "|") } ?? ""

        let txIdArray = txIds.split(separator: "|").map { String($0) }
        let txKeyArray = txKeys.split(separator: "|").map { String($0) }
        let sendResult = SendResult(txHashes: txIdArray, txKeys: txKeyArray, recipientAddress: address)

        beforeCommit(sendResult)

        // A failed commit is not a plain failure: an exception may come after the relay, and a
        // send split into several transactions may have relayed some of them before failing.
        // The refresh shows whatever was sent.
        let committed: Bool
        do {
            committed = try nativeCall { MONERO_PendingTransaction_commit(txPtr, "", false) }
        } catch {
            logger?.nativeError(error, context: "commit")
            committed = false
        }

        guard committed else {
            refresh()
            throw MoneroCoreError.transactionCommitFailed(Self.maybeSentMessage)
        }

        // The transaction is sent: nothing below may throw.

        if let memo {
            for txId in txIdArray {
                attempt("setUserNote") {
                    _ = try nativeCall { MONERO_Wallet_setUserNote(walletPtr, txId, memo) }
                }
            }
        }

        // Which outputs the committed transaction actually consumed: candidates from before
        // the send that wallet2 now marks as spent.
        attempt("outputsAfterSend") {
            let candidateKeyImages = Set(outputsBefore.map(\.keyImage))
            let spentNow = try fetchOutputs(walletPointer: walletPtr, account: account, includeSpent: true)
                .filter { $0.spent && candidateKeyImages.contains($0.output.keyImage) }
                .map(\.output)
            logOutputs("UTXOs spent by this transaction", spentNow)
        }

        startServicesIfAllowed(walletPointer: walletPtr, withListener: false)

        // Refresh to update balance and transactions; refresh() dispatches onto walletQueue itself
        refresh()

        return sendResult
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
