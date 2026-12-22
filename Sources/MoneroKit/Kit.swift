import CMonero // for MONERO_VERSION_getFull() in coreVersion
import Combine
import Foundation
import HsToolKit
import UIKit

public class Kit {
    public static let confirmationsThreshold: UInt64 = 10

    private let moneroCore: MoneroCore
    private let storage: GrdbStorage
    private let snapshot: WalletSnapshot
    private let logger: Logger
    private let kitId = UUID().uuidString
    private let lifecycleQueue = DispatchQueue(label: "io.horizontalsystems.monero_kit.kit_lifecycle_queue", qos: .utility)
    private let walletDirectoryName: String
    private var started = false
    private var cancellables = Set<AnyCancellable>()
    // Set when the wallet was paused for the background; only then does an activation resume it.
    // Only touched on lifecycleQueue.
    private var paused = false

    public weak var delegate: MoneroKitDelegate?

    public init(wallet: MoneroWallet, account: UInt32, restoreHeight: UInt64 = 0, walletId: String, node: Node, networkType: NetworkType = .mainnet, reachabilityManager: ReachabilityManager, logger: Logger?, moneroCoreLogLevel: Int32? = nil) throws {
        // Before any file is touched: an empty seed, address or view key cannot open or restore
        // anything.
        guard !wallet.isCleared else {
            throw MoneroKitError.invalidSeed
        }

        let baseDirectoryName = "MoneroKit/\(walletId)/network_\(networkType.rawValue)"
        let baseDirectoryUrl = try FileHandler.directoryURL(for: baseDirectoryName)

        let databasePath = baseDirectoryUrl.appendingPathComponent("storage").path
        storage = try GrdbStorage(databaseFilePath: databasePath)

        // Everything is read with `try` before any file is touched: a storage failure must not
        // look like a missing row, which would delete the native wallet below.
        let storedBlockHeights = try storage.getBlockHeights()
        let storedAccounts = try storage.getAccounts().compactMap { AccountInfo(account: $0) }
        let storedBalance = try storage.getBalance().map { BalanceInfo(balance: $0) }

        // The stored balance has no account, so it is only used for account 0, the default.
        let initialBalance = storedAccounts.first { $0.index == account }?.balance ?? (account == 0 ? storedBalance : nil)

        snapshot = try WalletSnapshot(
            balance: initialBalance,
            balanceAccount: account,
            accounts: storedAccounts,
            walletHeight: storedBlockHeights.map { UInt64(clamping: $0.walletHeight) },
            addresses: storage.getAllAddresses()
        )

        // A pending reset is finished by `startCore`, under KitManager: not here, where another
        // kit of the same wallet may still have the files open.
        walletDirectoryName = "\(baseDirectoryName)/monero_core"

        let walletPath = try FileHandler.directoryURL(for: walletDirectoryName).appendingPathComponent("wallet").path
        let logger = logger ?? Logger(minLogLevel: .verbose)
        self.logger = logger

        moneroCore = MoneroCore(
            wallet: wallet,
            account: account,
            initialBalance: initialBalance.map { MoneroCore.Balance(all: UInt64(clamping: $0.all), unlocked: UInt64(clamping: $0.unlocked)) },
            walletPath: walletPath,
            walletPassword: walletId,
            node: node,
            restoreHeight: restoreHeight,
            networkType: networkType,
            reachabilityManager: reachabilityManager,
            logger: logger,
            moneroCoreLogLevel: moneroCoreLogLevel
        )

        moneroCore.delegate = self

        if snapshot.addresses(accountIndex: Int(account)).isEmpty {
            var indices: [UInt32] = [0]

            if account == 0 {
                if case .watch = wallet {
                    // Only the primary address is known without the spend key.
                } else {
                    indices.append(1)
                }
            }

            for index in indices {
                let address = try MoneroCore.address(wallet: wallet, account: account, index: index, networkType: networkType)
                guard !address.isEmpty else { continue }

                snapshot.merge(addresses: [(index: Int(index), address: address)], accountIndex: Int(account))
                try storage.add(subAddress: SubAddress(address: address, index: Int(index), accountIndex: Int(account)))
            }
        }

        subscribeToBackgroundNotifications()
    }

    private func subscribeToBackgroundNotifications() {
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                self?.handleDidEnterBackground()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.handleDidBecomeActive()
            }
            .store(in: &cancellables)

        BackgroundModeObserver.shared.foregroundFromExpiredBackgroundPublisher
            .sink { [weak self] in
                self?.handleForegroundFromExpiredBackground()
            }
            .store(in: &cancellables)
    }

    private func handleDidEnterBackground() {
        lifecycleQueue.async { [weak self] in
            guard let self, started else { return }
            moneroCore.pause()
            paused = true
        }
    }

    private func handleForegroundFromExpiredBackground() {
        lifecycleQueue.async { [weak self] in
            guard let self, started else { return }
            let wasPaused = paused

            // A restart that does not run (the wallet is idle) must still resume a paused wallet,
            // or it stays paused.
            if !_restart(), wasPaused {
                moneroCore.resume()
            }
            paused = false
        }
    }

    private func handleDidBecomeActive() {
        lifecycleQueue.async { [weak self] in
            // Activations without a pause (for example after a system alert) leave the wallet as it
            // is: a resume would turn "synced" into "connecting".
            guard let self, started, paused else { return }
            paused = false
            moneroCore.resume()
        }
    }

    deinit {
        let moneroCore = moneroCore
        let kitId = kitId
        let started = started

        lifecycleQueue.async {
            guard started else { return }

            moneroCore.stop()
            KitManager.shared.removeRunning(kitId: kitId)
        }
    }

    // Storage failures at runtime are logged only: the snapshot keeps the values correct in
    // memory, and a later write brings the storage up to date.
    @discardableResult
    private func store(_ context: String, _ body: () throws -> Void) -> Bool {
        do {
            try body()
            return true
        } catch {
            logger.storageError(error, context: context)
            return false
        }
    }

    // Methods interacting with the cached wallet data

    public var lastBlockInfo: UInt64 {
        moneroCore.blockHeights?.0 ?? snapshot.walletHeight ?? 0
    }

    public var walletState: WalletState {
        moneroCore.state
    }

    public var balanceInfo: BalanceInfo {
        // 0 only when the wallet has never reported a balance for the active account.
        snapshot.balance(account: moneroCore.account) ?? .init(all: 0, unlocked: 0)
    }

    public var receiveAddress: String {
        snapshot.receiveAddress(accountIndex: Int(activeAccount)) ?? ""
    }

    public var usedAddresses: [SubAddress] {
        snapshot.addresses(accountIndex: Int(activeAccount))
    }

    public var activeAccount: UInt32 {
        moneroCore.account
    }

    public var accounts: [AccountInfo] {
        snapshot.accounts
    }

    /// Switches which account balances, addresses and transactions are reported for.
    /// The wallet scans all accounts in a single refresh pass, so no restart or rescan happens.
    public func setActiveAccount(_ index: UInt32) {
        // Order matters: balances reported for the previous account are dropped from here on, so
        // an in-flight refresh cannot overwrite the new account's balance. One check-and-switch.
        guard moneroCore.setActiveAccount(index) else { return }

        // The known balance of the new account right away, so `balanceInfo` never reads 0 for
        // an account with a known balance; the refresh confirms it shortly after. An account
        // that is not known yet shows 0 until that refresh, never the balance of the previous one.
        if let known = snapshot.account(index: index)?.balance {
            snapshot.seed(balance: known, account: index)
        }

        // Make sure the account has at least its primary address so receiveAddress works soon
        // after the switch. Derived on walletQueue, so this does not wait for a refresh.
        if snapshot.addresses(accountIndex: Int(index)).isEmpty {
            addAddress(index: 0, account: index)
        }

        // Queued before the refresh, so its reports come after these. Emissions ride the same
        // serial event queue as every other delegate callback, so they never overlap.
        moneroCore.globalEventQueue.async { [weak self] in
            guard let self else { return }

            // Only while this account is still active: after a later switch, that switch's block
            // seeds, stores and reports, and a report from here would flash this account's balance.
            if moneroCore.account == index {
                // Again, in order with the balance events: a switch away and back, or a report of
                // the previous account in flight during the switch, may have replaced the seed.
                if let known = snapshot.account(index: index)?.balance {
                    snapshot.seed(balance: known, account: index)
                }

                // The stored balance has no account. It is written here, on the event queue, in
                // order with the balance events: an event of the previous account that comes later
                // finds the account switched and is dropped, so it cannot overwrite this.
                if let balanceInfo = snapshot.balance(account: index) {
                    store("setActiveAccount.balance") {
                        try self.storage.update(balance: Balance(balanceInfo: balanceInfo))
                    }
                }

                delegate?.balanceDidChange(balanceInfo: balanceInfo)
            }
            delegate?.accountsUpdated(accounts: accounts)
            // Not while the account has no address yet: the app would show "" as the receive
            // address. The completion of addAddress reports it.
            let addresses = snapshot.addresses(accountIndex: Int(index))
            if moneroCore.account == index, !addresses.isEmpty {
                delegate?.subAddressesUpdated(subaddresses: addresses)
            }

            do {
                let transactions = try fetchTransactions(descending: true, type: nil, limit: nil)
                delegate?.transactionsUpdated(inserted: [], updated: transactions)
            } catch {
                // An empty list here would look like a lost history.
                logger.storageError(error, context: "setActiveAccount.transactions")
            }
        }

        // After the snapshot update: the next refresh reports every value of the new account,
        // even one equal to the last report of the previous account.
        moneroCore.invalidateCache()
        moneroCore.refresh()
    }

    /// Asynchronous: the address is derived on the wallet queue, which a refresh can hold for a
    /// while, and is merged and reported on the event queue.
    private func addAddress(index: Int, account: UInt32) {
        moneroCore.address(index: index, account: account) { [weak self] result in
            guard let self else { return }

            let address: String
            switch result {
            case let .success(value): address = value
            case let .failure(error):
                logger.nativeError(error, context: "address")
                return
            }
            guard !address.isEmpty else { return }

            snapshot.merge(addresses: [(index: index, address: address)], accountIndex: Int(account))
            store("addAddress") {
                try self.storage.add(subAddress: SubAddress(address: address, index: index, accountIndex: Int(account)))
            }

            let addresses = snapshot.addresses(accountIndex: Int(account))
            if account == moneroCore.account, !addresses.isEmpty {
                delegate?.subAddressesUpdated(subaddresses: addresses)
            }
        }
    }

    /// Waits for the wallet queue, which a refresh can hold for seconds: do not call on the main
    /// thread.
    public func createAccount(label: String? = nil) throws -> AccountInfo {
        let account = try moneroCore.createAccount(label: label)
        snapshot.addIfMissing(account: account)
        return account
    }

    /// Waits for the wallet queue, which a refresh can hold for seconds: do not call on the main
    /// thread.
    public func setAccountLabel(accountIndex: UInt32, label: String) throws {
        try moneroCore.setAccountLabel(accountIndex: accountIndex, label: label)
        snapshot.update(label: label.isEmpty ? nil : label, accountIndex: accountIndex)
    }

    public var statusInfo: [(String, Any)] {
        var status = [(String, Any)]()

        let (walletHeight, daemonHeight) = moneroCore.blockHeights.map { ("\($0)", "\($1)") } ?? ("n/a", "n/a")
        let lastSyncedWalletHeight = snapshot.walletHeight.map { "\($0)" } ?? "n/a"
        status.append(("Wallet Status", walletState.description))
        status.append(("Last Block Height", "\(lastBlockInfo)"))
        status.append(("Last Synced Wallet Height", lastSyncedWalletHeight))
        status.append(("Wallet Height", walletHeight))
        status.append(("Daemon Height", daemonHeight))
        status.append(("Kit started", started ? "yes" : "no"))
        status.append(("Node", moneroCore.node.description))

        return status
    }

    public func transactions(fromHash: String? = nil, descending: Bool, type: TransactionFilterType?, limit: Int?) -> [TransactionInfo] {
        do {
            return try fetchTransactions(fromHash: fromHash, descending: descending, type: type, limit: limit)
        } catch {
            logger.storageError(error, context: "transactions")
            return []
        }
    }

    /// Same as `transactions(fromHash:descending:type:limit:)`, but reports a storage failure
    /// instead of returning an empty list or restarting from the first page.
    public func fetchTransactions(fromHash: String? = nil, descending: Bool, type: TransactionFilterType?, limit: Int?) throws -> [TransactionInfo] {
        let fromTimestamp = try fromHash.flatMap { try storage.transaction(byHash: $0)?.timestamp }
        let transactions = try storage.transactions(fromTimestamp: fromTimestamp, descending: descending, type: type, limit: limit, accountIndex: Int(activeAccount))
        let privateTxData = try storage.allPrivateTxData()

        return transactions.map { TransactionInfo(transaction: $0, privateTxData: privateTxData[$0.hash]) }
    }

    // Methods interacting with moneroCore

    private func _start() {
        guard !started else { return }
        started = true

        // Only here, after the guard: a start of a running kit must not replace its state.
        moneroCore.setConnectingState(waiting: false)

        var kitState = KitManager.shared.checkAndGetInitialState(kitId: kitId)

        while kitState == .waiting {
            moneroCore.setConnectingState(waiting: true)
            Thread.sleep(forTimeInterval: 1.0)
            kitState = KitManager.shared.checkAndGetState(kitId: kitId)
        }

        if kitState == .running {
            moneroCore.setConnectingState(waiting: false)
            do {
                try startCore()
            } catch {
                logger.storageError(error, context: "start")
                moneroCore.setStartError(error)
            }
        }
    }

    private func startCore() throws {
        // A reset whose marker could not be cleared must not be restored on top of: every start
        // finishes it first (or fails again), so nothing restores while the marker is set.
        // Without the seed (cleared after the first open) the files are kept and the start fails:
        // they cannot be restored now, and the next kit, created with the seed, finishes it.
        if !moneroCore.canRestore, try storage.isResetPending() {
            throw MoneroCoreError.seedRequired
        }
        try Self.finishPendingReset(storage: storage, walletDirectoryName: walletDirectoryName)

        do {
            try moneroCore.start()
        } catch MoneroCoreError.restoreHeightDontMatch {
            try resetWallet()
            try moneroCore.start()

            moneroCore.globalEventQueue.async { [weak self] in
                guard let self else { return }
                delegate?.balanceDidChange(balanceInfo: balanceInfo)
            }
        }
    }

    /// Removes the native files of a reset that cleared the storage but did not get to remove them.
    /// Only then: the files hold notes, labels and transaction keys, and a missing storage row
    /// (a failed write, a recreated database) is no reason to delete them.
    static func finishPendingReset(storage: GrdbStorage, walletDirectoryName: String) throws {
        guard try storage.isResetPending() else { return }

        try FileHandler.remove(for: walletDirectoryName)
        _ = try FileHandler.directoryURL(for: walletDirectoryName)
        try storage.clearResetMarker()
    }

    /// Storage goes first, with the reset marker: if it cannot be cleared, the native files stay
    /// and nothing is lost. If the files cannot be removed after that, or the marker cannot be
    /// cleared, the marker makes the next start (`startCore`) remove them before anything is
    /// restored.
    private func resetWallet() throws {
        // Without the seed the wallet cannot be restored: keep everything.
        guard moneroCore.canRestore else {
            throw MoneroCoreError.seedRequired
        }

        try storage.clearStorage()

        moneroCore.invalidateCache()
        // Read once: the addresses kept and the ones stored belong to the same account.
        let account = Int(activeAccount)
        let initialAddresses = snapshot.reset(keepingInitialAddressesOf: account)
        store("resetWallet.addresses") {
            try storage.update(subAddresses: initialAddresses, accountIndex: account)
        }

        try FileHandler.remove(for: walletDirectoryName)
        _ = try FileHandler.directoryURL(for: walletDirectoryName)

        // A restore on top of a pending marker would be removed by the next start,
        // together with what the restored wallet gained meanwhile (notes, labels, keys of new
        // sends). So the clear is retried once, and if it still fails nothing is restored: this
        // start fails, and the next one finishes the reset in `startCore` before opening.
        do {
            try storage.clearResetMarker()
        } catch {
            logger.storageError(error, context: "resetWallet.marker")
            try storage.clearResetMarker()
        }
    }

    private func _stop() {
        guard started else { return }
        started = false
        paused = false

        moneroCore.stop()
        KitManager.shared.removeRunning(kitId: kitId)
    }

    /// False when nothing was done because the wallet is idle.
    @discardableResult
    private func _restart() -> Bool {
        if case .idle = moneroCore.state { return false }

        _stop()

        if !KitManager.shared.waitingKitExists() {
            _start()
        }

        return true
    }

    public func start() {
        lifecycleQueue.async { [weak self] in self?._start() }
    }

    public func stop() {
        lifecycleQueue.async { [weak self] in self?._stop() }
    }

    public func refresh() {
        lifecycleQueue.async { [weak self] in
            guard let self,
                  started,
                  KitManager.shared.isRunning(kitId: self.kitId) else { return }

            switch moneroCore.state {
            case .connecting, .syncing, .synced: moneroCore.refresh()
            case .notSynced: restart()
            case .idle: ()
            }
        }
    }

    public func restart() {
        lifecycleQueue.async { [weak self] in self?._restart() }
    }

    /// Outputs spendable by the active account. Enumeration takes the wallet2 mutex, which the
    /// background refresh thread can hold for seconds - do not call from the main thread.
    public func unspentOutputs() throws -> [UnspentOutput] {
        try moneroCore.unspentOutputs()
    }

    /// Builds and signs the transaction now and keeps it, so that the screen that confirms a send
    /// shows the fee and the amount of the transaction that will go out, and `commit` only has
    /// to broadcast it.
    ///
    /// The kit keeps one prepared transaction: a new `prepareSend` (even one that fails) or a
    /// `send` ends the previous one, and so do `discard`, `stop` and a restart of the wallet.
    /// Call `discard` when it will not be committed; one that is never committed or discarded is
    /// freed when the wallet closes.
    ///
    /// Throws what `send` throws for a transaction that cannot be built
    /// (`MoneroCoreError.walletNotInitialized`, `.insufficientFunds`, `.invalidSelectedInputs`,
    /// `.transactionSendFailed`, `.nativeException`).
    ///
    /// Talks to the node (seconds) and waits for the wallet queue: do not call on the main thread.
    public func prepareSend(to address: String, amount: SendAmount, priority: SendPriority = .default, memo: String? = nil, selectedKeyImages: [String]? = nil) throws -> PreparedSend {
        try moneroCore.prepare(to: address, amount: amount, priority: priority, memo: memo, selectedKeyImages: selectedKeyImages)
    }

    /// Broadcasts the transaction built by `prepareSend`, as it was built, and returns its
    /// transaction hashes.
    ///
    /// Safe to call again with the same handle: a transaction that was sent returns the same
    /// hashes without being broadcast again, and one whose commit had an unclear outcome is
    /// broadcast again as the very same transaction, which cannot pay twice.
    ///
    /// - `PreparedSendError` with `nothingWasSent == true` (`.superseded`, `.discarded`,
    ///   `.walletClosed`, `.expired`, `.fundsChanged`, `.chainReorganized`, `.nodeUnreachable`):
    ///   this transaction was never broadcast. Prepare again and show the new fee and amount;
    ///   after `.nodeUnreachable` the handle is still valid and can be committed again.
    /// - `PreparedSendError` with `nothingWasSent == false` (`.inputsAlreadySpent`,
    ///   `.rejectedByNode`, `.outcomeUnknown`): the handle is gone, and a payment may exist.
    ///   Check the transactions before anything is prepared again.
    /// - `MoneroCoreError.transactionCommitFailed`: the transaction may have been sent (the
    ///   same as for `send`). The handle is kept: `commit` with it tries the same transaction
    ///   again. Do not prepare a new one before checking the transactions.
    ///
    /// Waits for the wallet queue and the network: do not call on the main thread.
    @discardableResult public func commit(_ prepared: PreparedSend) throws -> [String] {
        try moneroCore.commit(prepared: prepared, beforeCommit: savePrivateTxData)
    }

    /// Frees a prepared transaction that will not be committed. Returns at once and does nothing
    /// for one that has already ended.
    public func discard(_ prepared: PreparedSend) {
        moneroCore.discard(prepared: prepared)
    }

    /// Builds and broadcasts in one step. Ends the transaction prepared by `prepareSend`, if any.
    /// Waits for the wallet queue and the network: do not call on the main thread.
    @discardableResult public func send(to address: String, amount: SendAmount, priority: SendPriority = .default, memo: String?, selectedKeyImages: [String]? = nil) throws -> [String] {
        try moneroCore.send(to: address, amount: amount, priority: priority, memo: memo, selectedKeyImages: selectedKeyImages, beforeCommit: savePrivateTxData)
    }

    // Before the commit: a commit that fails after the relay still leaves the payment
    // proof. A row of a transaction that never went out is harmless (keyed by hash), and
    // a failed write must not stop the send.
    // One write for all transactions of a split send, retried once; if it still fails,
    // one write per row, so a single bad row does not lose the proofs of the others.
    private func savePrivateTxData(pending: MoneroCore.SendResult) {
        let rows = zip(pending.txHashes, pending.txKeys).map { PrivateTxData(txHash: $0, txKey: $1, recipientAddress: pending.recipientAddress) }
        if !store("savePrivateTxData", { try storage.savePrivateTxData(rows) }),
           !store("savePrivateTxData.retry", { try storage.savePrivateTxData(rows) })
        {
            for row in rows {
                store("savePrivateTxData.row") { try storage.savePrivateTxData([row]) }
            }
        }
    }

    /// Waits for the wallet queue, which a refresh can hold for seconds: do not call on the main
    /// thread.
    public func estimateFee(address: String, amount: SendAmount, priority: SendPriority = .default) throws -> UInt64 {
        try moneroCore.estimateFee(address: address, amount: amount, priority: priority)
    }
}

extension Kit: MoneroCoreDelegate {
    func walletStateDidChange(state: WalletState) {
        if let (walletHeight, daemonHeight) = moneroCore.blockHeights {
            snapshot.update(walletHeight: walletHeight)
            store("blockHeights") {
                try storage.update(blockHeights: BlockHeights(daemonHeight: Int(clamping: daemonHeight), walletHeight: Int(clamping: walletHeight)))
            }
        }

        delegate?.walletStateDidChange(state: state)
    }

    func subAddresssesDidChange(subAddresses: [MoneroCore.SubAddress], account: UInt32) {
        if account == 0, subAddresses.count <= 1 {
            // 0 account must keep 2 addresses created on Kit initialization
            return
        } else if subAddresses.count == 0 {
            // > 0 accounts must keep 1 address created on Kit initialization
            return
        }

        let addresses = snapshot.merge(addresses: subAddresses.map { (index: $0.index, address: $0.address) }, accountIndex: Int(account))
        store("subAddresses") {
            try storage.update(subAddresses: addresses, accountIndex: Int(account))
        }

        let activeAddresses = snapshot.addresses(accountIndex: Int(account))
        if account == moneroCore.account, !activeAddresses.isEmpty {
            delegate?.subAddressesUpdated(subaddresses: activeAddresses)
        }
    }

    func accountsDidChange(accounts: [AccountInfo]) {
        snapshot.update(accounts: accounts)

        let stored = store("accounts") {
            try storage.update(accounts: accounts.map {
                Account(index: Int($0.index), label: $0.label, all: UInt64(clamping: $0.balance.all), unlocked: UInt64(clamping: $0.balance.unlocked))
            })
        }
        if !stored {
            moneroCore.invalidateCache()
        }

        delegate?.accountsUpdated(accounts: accounts)
    }

    func balanceDidChange(balance: MoneroCore.Balance, account: UInt32) {
        // Read before the account was switched: the new account's refresh is already queued.
        guard account == moneroCore.account else { return }

        let balanceInfo = BalanceInfo(all: Int64(clamping: balance.all), unlocked: Int64(clamping: balance.unlocked))
        snapshot.update(balance: balanceInfo, account: account)

        // Switched meanwhile: not stored or reported. The switch's event-queue block, which runs
        // after this, seeds the new account again and reports it.
        guard account == moneroCore.account else { return }

        let stored = store("balance") {
            try storage.update(balance: Balance(balanceInfo: balanceInfo))
        }
        if !stored {
            moneroCore.invalidateCache()
        }

        delegate?.balanceDidChange(balanceInfo: balanceInfo)
    }

    func transactionsDidChange(transactions: [MoneroCore.Transaction]) {
        var storedSelfSends: [Transaction] = []
        store("selfSendTransactions") { storedSelfSends = try storage.selfSendTransactions() }

        let transactionRecords = TransactionRecords.make(
            from: transactions,
            addresses: { snapshot.addresses(accountIndex: $0) },
            stored: storedSelfSends
        )

        store("transactions") { try storage.update(transactions: transactionRecords) }

        var privateTxData: [String: PrivateTxData] = [:]
        store("privateTxData") { privateTxData = try storage.allPrivateTxData() }

        let account = moneroCore.account
        let activeAccount = Int(account)
        let transactionInfos = transactionRecords
            .filter { $0.accountIndex == activeAccount }
            .map { TransactionInfo(transaction: $0, privateTxData: privateTxData[$0.hash]) }
        delegate?.transactionsUpdated(inserted: [], updated: transactionInfos)

        // Mark used addresses, per account
        var usedAddresses: [Int: [Int: Int]] = [:]
        for transaction in transactions {
            guard transaction.direction == .in else { continue }
            for index in transaction.subaddrIndices {
                usedAddresses[Int(transaction.subaddrAccount), default: [:]][index, default: 0] += 1
            }
        }

        snapshot.update(addressTransactionCounts: usedAddresses)
        store("addressTransactionCounts") { try storage.update(addressTransactionCounts: usedAddresses) }

        // Generate extra unused addresses for the active account
        if let lastUsedAddressIndex = usedAddresses[activeAccount]?.keys.max() {
            // We assume that there's at least 2 addresses in storage. Even if there's no transactions.
            addAddress(index: lastUsedAddressIndex + 1, account: account)
        }
    }
}

public extension Kit {
    static func removeAll(except excludedFiles: [String]) throws {
        try FileHandler.removeAll(except: excludedFiles)
    }

    static func isValid(address: String, networkType: NetworkType) -> Bool {
        MoneroCore.isValid(address: address, networkType: networkType)
    }

    static func isValid(viewKey: String, address: String, isViewKey: Bool, networkType: NetworkType) -> Bool {
        MoneroCore.isValid(viewKey: viewKey, address: address, isViewKey: isViewKey, networkType: networkType)
    }

    static func key(wallet: MoneroWallet, privateKey: Bool, spendKey: Bool) throws -> String? {
        try MoneroCore.key(wallet: wallet, privateKey: privateKey, spendKey: spendKey)
    }

    static func address(wallet: MoneroWallet, account: UInt32, index: UInt32) throws -> String? {
        try MoneroCore.address(wallet: wallet, account: account, index: index, networkType: .mainnet)
    }

    /// Monero core version compiled into the bundled xcframework, e.g. "0.18.5.1-c1b843525".
    /// Read from the native library itself, so it cannot drift from the binary actually in use.
    static var coreVersion: String {
        guard let cString = MONERO_VERSION_getFull() else { return "unknown" }
        // Static string owned by the library - must not be freed.
        return String(cString: cString)
    }
}

public enum MoneroKitError: Error {
    case invalidWalletId
    case invalidSeed
}

/// Fixed texts: safe to show and to log.
extension MoneroKitError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidWalletId: return "The wallet id is not valid"
        case .invalidSeed: return "The wallet seed is not valid"
        }
    }
}

public protocol MoneroKitDelegate: AnyObject {
    func balanceDidChange(balanceInfo: BalanceInfo)
    func subAddressesUpdated(subaddresses: [SubAddress])
    func transactionsUpdated(inserted: [TransactionInfo], updated: [TransactionInfo])
    func walletStateDidChange(state: WalletState)
    func accountsUpdated(accounts: [AccountInfo])
}

public extension MoneroKitDelegate {
    // Optional: only delegates interested in multi-account state need to implement it.
    func accountsUpdated(accounts _: [AccountInfo]) {}
}
