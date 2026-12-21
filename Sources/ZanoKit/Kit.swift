import CZano // for ZANO_PlainWallet_getVersion() in coreVersion
import Foundation
import HsToolKit

public class Kit {
    public static let confirmationsThreshold: UInt64 = 10

    private let zanoCore: ZanoCore
    private let storage: GrdbStorage
    private let snapshot: WalletSnapshot
    private let logger: Logger
    private let kitId = UUID().uuidString
    private let lifecycleQueue = DispatchQueue(label: "io.horizontalsystems.zano_kit.kit_lifecycle_queue", qos: .utility)
    private let walletDirectoryName: String
    private var started = false

    public weak var delegate: ZanoKitDelegate?

    /// - Parameter pinnedAssetIds: asset ids added to the wallet's local whitelist once the daemon
    ///   connection is up. Defaults to the bundled global-whitelist snapshot on mainnet (empty on
    ///   testnet) so those assets stay visible when the wallet's runtime whitelist fetch fails.
    public init(wallet: ZanoWallet, walletId: String, daemonAddress: String, networkType: NetworkType = .mainnet, reachabilityManager: ReachabilityManager, logger: Logger?, zanoCoreLogLevel: Int32? = nil, pinnedAssetIds: [String]? = nil) throws {
        // Before any file is touched: an empty seed cannot open or restore anything.
        guard !wallet.isCleared else {
            throw ZanoKitError.invalidSeed
        }

        let baseDirectoryName = "ZanoKit/\(walletId)/network_\(networkType.rawValue)"
        let baseDirectoryUrl = try FileHandler.directoryURL(for: baseDirectoryName)

        let databasePath = baseDirectoryUrl.appendingPathComponent("storage").path
        storage = try GrdbStorage(databaseFilePath: databasePath)

        // Read with `try`: a storage failure must not look like a missing creation timestamp,
        // which would make the core overwrite the stored restore point.
        let storedCreationTimestamp = try storage.getCreationTimestamp()
        let sentTransfers = try storage.allSentTransfers()

        snapshot = try WalletSnapshot(
            assets: storage.getAllAssets().map { AssetInfo(asset: $0) },
            balances: storage.getAllBalances().map { BalanceInfo(balance: $0) },
            blockHeights: storage.getBlockHeights().map { (wallet: $0.walletHeight, daemon: $0.daemonHeight) }
        )

        walletDirectoryName = "\(baseDirectoryName)/zano_core"
        let walletDirectoryUrl = try FileHandler.directoryURL(for: walletDirectoryName)
        let walletPath = walletDirectoryUrl.appendingPathComponent("wallet").path
        let workingDir = walletDirectoryUrl.path

        let logger = logger ?? Logger(minLogLevel: .verbose)
        self.logger = logger

        zanoCore = try ZanoCore(
            wallet: wallet,
            walletPath: walletPath,
            workingDir: workingDir,
            walletPassword: walletId,
            daemonAddress: daemonAddress,
            networkType: networkType,
            reachabilityManager: reachabilityManager,
            logger: logger,
            zanoCoreLogLevel: zanoCoreLogLevel,
            storedCreationTimestamp: storedCreationTimestamp,
            pinnedAssetIds: pinnedAssetIds ?? (networkType == .mainnet ? GlobalWhitelistAssetIds : []),
            onFirstRestore: { [weak storage] timestamp in
                do {
                    try storage?.saveCreationTimestamp(timestamp)
                } catch {
                    // The next launch treats the wallet as restored for the first time again.
                    logger.storageError(error, context: "creationTimestamp")
                }
            }
        )

        // Restore in-memory sent transfer map from persisted GRDB records
        zanoCore.setSentTransfers(sentTransfers.map {
            ZanoCore.SendResult(txHash: $0.txHash, assetId: $0.assetId, amount: UInt64(bitPattern: $0.amount), address: $0.address)
        })

        zanoCore.delegate = self
    }

    deinit {
        let zanoCore = zanoCore
        let kitId = kitId
        let started = started

        lifecycleQueue.async {
            guard started else { return }

            zanoCore.stop()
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

    // MARK: - Public Properties

    public var lastBlockInfo: UInt64 {
        if let heights = zanoCore.blockHeights {
            return heights.0
        }
        return snapshot.blockHeights?.wallet ?? 0
    }

    public var daemonBlockHeight: UInt64 {
        if let heights = zanoCore.blockHeights {
            return heights.1
        }
        return snapshot.blockHeights?.daemon ?? 0
    }

    public var walletState: WalletState {
        zanoCore.state
    }

    public var receiveAddress: String {
        zanoCore.walletAddress
    }

    public var statusInfo: [(String, Any)] {
        var info: [(String, Any)] = []
        info.append(("State", walletState.description))
        if let heights = zanoCore.blockHeights {
            info.append(("Wallet Height", heights.0))
            info.append(("Daemon Height", heights.1))
        }
        info.append(("Node", redactedAddress(zanoCore.daemonAddress)))
        return info
    }

    // MARK: - Assets

    public var assets: [AssetInfo] {
        snapshot.assets
    }

    public func asset(byId assetId: String) -> AssetInfo? {
        snapshot.assets.first { $0.assetId == assetId }
    }

    // MARK: - Balances

    public var balances: [BalanceInfo] {
        snapshot.balances
    }

    public func balance(forAssetId assetId: String) -> BalanceInfo? {
        snapshot.balances.first { $0.assetId == assetId }
    }

    public var nativeBalance: BalanceInfo {
        // 0 only when the wallet has never reported a native balance.
        balance(forAssetId: ZanoAssetId) ?? BalanceInfo(assetId: ZanoAssetId, total: 0, unlocked: 0)
    }

    // MARK: - Transactions

    public func transactions(assetId: String? = nil, fromHash: String? = nil, descending: Bool = true, type: TransactionFilterType? = nil, limit: Int? = nil) -> [TransactionInfo] {
        do {
            return try fetchTransactions(assetId: assetId, fromHash: fromHash, descending: descending, type: type, limit: limit)
        } catch {
            logger.storageError(error, context: "transactions")
            return []
        }
    }

    /// Same as `transactions(assetId:fromHash:descending:type:limit:)`, but reports a storage
    /// failure instead of returning an empty list or restarting from the first page.
    public func fetchTransactions(assetId: String? = nil, fromHash: String? = nil, descending: Bool = true, type: TransactionFilterType? = nil, limit: Int? = nil) throws -> [TransactionInfo] {
        let fromTimestamp = try fromHash.flatMap { try storage.transaction(byHash: $0)?.timestamp }

        return try storage.transactions(assetId: assetId, fromTimestamp: fromTimestamp, descending: descending, type: type, limit: limit)
            .map { TransactionInfo(transaction: $0) }
    }

    // MARK: - Lifecycle Methods

    private func _start() {
        guard !started else { return }
        started = true

        // Only here, after the guard: a start of a running kit must not replace its state.
        zanoCore.setConnectingState(waiting: false)

        var kitState = KitManager.shared.checkAndGetInitialState(kitId: kitId)

        while kitState == .waiting {
            zanoCore.setConnectingState(waiting: true)
            Thread.sleep(forTimeInterval: 1.0)
            kitState = KitManager.shared.checkAndGetState(kitId: kitId)
        }

        if kitState == .running {
            zanoCore.setConnectingState(waiting: false)
            do {
                try startCore()
            } catch {
                logger.storageError(error, context: "start")
                zanoCore.setStartError(error)
            }
        }
    }

    private func startCore() throws {
        do {
            try zanoCore.start()
        } catch ZanoCoreError.restoreHeightDontMatch {
            // Without the seed the wallet cannot be restored: keep everything.
            guard zanoCore.canRestore else {
                throw ZanoCoreError.seedRequired
            }

            // Storage goes first: if it cannot be cleared, the native files stay and nothing is lost.
            try storage.clearStorage()
            snapshot.reset()
            zanoCore.setSentTransfers([])
            zanoCore.invalidateCache()

            try FileHandler.remove(for: walletDirectoryName)
            _ = try FileHandler.directoryURL(for: walletDirectoryName)

            // Only now that the files are gone: while they exist, the old timestamp keeps the
            // mismatch detected. Without a stored value the restore's own timestamp is adopted,
            // also on the next launch if saving it fails.
            store("resetWallet.creationTimestamp") {
                try storage.deleteCreationTimestamp()
            }

            try zanoCore.start()
        }
    }

    private func _stop() {
        guard started else { return }
        started = false

        zanoCore.stop()
        KitManager.shared.removeRunning(kitId: kitId)
    }

    private func _restart() {
        _stop()
        _start()
    }

    public func start() {
        lifecycleQueue.async { [weak self] in
            self?._start()
        }
    }

    public func stop() {
        lifecycleQueue.async { [weak self] in
            self?._stop()
        }
    }

    public func refresh() {
        lifecycleQueue.async { [weak self] in
            guard let self,
                  started,
                  KitManager.shared.isRunning(kitId: kitId) else { return }

            if case .notSynced(error: .startError) = zanoCore.state {
                // The wallet did not open, so there is nothing to refresh: try to open it again.
                _restart()
            } else {
                zanoCore.refresh()
            }
        }
    }

    public func restart() {
        lifecycleQueue.async { [weak self] in
            self?._restart()
        }
    }

    // MARK: - Sending

    @discardableResult
    public func send(to address: String, assetId: String = ZanoAssetId, amount: SendAmount, priority: SendPriority = .default, memo: String?) throws -> String {
        // The real fee, never the fallback of `estimateFee`: waits for a library start or stop.
        let fee = try ZanoWalletAPI.estimateFee(priority: UInt64(priority.rawValue))
        let amountValue: UInt64

        switch amount {
        case .value:
            amountValue = try amount.resolvedValue()
        case .all:
            // For send all, use unlocked balance
            guard let balance = zanoCore.getBalance(forAssetId: assetId) else {
                throw ZanoCoreError.insufficientFunds("0")
            }
            if assetId == ZanoAssetId {
                // For native ZANO, subtract fee from balance (fee is paid in ZANO)
                if balance.unlocked <= Int64(clamping: fee) {
                    throw ZanoCoreError.insufficientFunds("0")
                }
                amountValue = UInt64(balance.unlocked) - fee
            } else {
                // For other assets, send full balance (fee is paid separately in ZANO)
                if balance.unlocked <= 0 {
                    throw ZanoCoreError.insufficientFunds("0")
                }
                amountValue = UInt64(balance.unlocked)
            }
        }

        let result = try zanoCore.send(to: address, assetId: assetId, amount: amountValue, fee: fee, comment: memo)
        // The transaction is already sent, so this must not fail the send.
        store("saveSentTransfer") {
            try storage.saveSentTransfer(SentTransfer(txHash: result.txHash, assetId: result.assetId, amount: Int64(bitPattern: result.amount), address: result.address))
        }
        return result.txHash
    }

    /// The fee `send` charges. When the library cannot report it, or is busy starting or stopping
    /// (this never waits), returns the core's default fee (TX_DEFAULT_FEE, 0.01 ZANO), which is
    /// what the library reports for every priority today; `send` then reads the fee itself,
    /// waiting if needed, and fails instead of using a fallback.
    public func estimateFee(priority: SendPriority = .default) -> UInt64 {
        do {
            // Never waits for init2 or deinit: called from the UI.
            return try ZanoWalletAPI.estimateFeeIfFree(priority: UInt64(priority.rawValue)) ?? ZanoWalletAPI.defaultFee
        } catch {
            logger.nativeError(error, context: "estimateFee")
            return ZanoWalletAPI.defaultFee
        }
    }

    // MARK: - Asset Whitelist

    /// Adds an asset to the wallet's local whitelist so its balance and transactions start being
    /// reported, resolving the descriptor from the daemon. Requires the kit to be started and the
    /// daemon reachable. Returns the resolved descriptor when the daemon provides one.
    @discardableResult
    public func addAssetToWhitelist(assetId: String) throws -> AssetInfo? {
        try zanoCore.addAssetToWhitelist(assetId: assetId).map { AssetInfo(asset: Asset(
            assetId: $0.assetId,
            ticker: $0.ticker,
            fullName: $0.fullName,
            decimalPoint: $0.decimalPoint,
            totalMaxSupply: $0.totalMaxSupply,
            currentSupply: $0.currentSupply,
            metaInfo: $0.metaInfo
        )) }
    }

    public func removeAssetFromWhitelist(assetId: String) throws {
        try zanoCore.removeAssetFromWhitelist(assetId: assetId)
    }

    /// Queues an asset id for whitelist pinning, retrying until the daemon confirms.
    /// Unlike addAssetToWhitelist, safe to call before the connection is up.
    public func pinAssetToWhitelist(assetId: String) {
        zanoCore.pinAssetToWhitelist(assetId: assetId)
    }
}

// MARK: - ZanoCoreDelegate

extension Kit: ZanoCoreDelegate {
    func assetsDidChange(assets: [ZanoCore.Asset]) {
        let assetRecords = assets.map { asset in
            Asset(
                assetId: asset.assetId,
                ticker: asset.ticker,
                fullName: asset.fullName,
                decimalPoint: asset.decimalPoint,
                totalMaxSupply: asset.totalMaxSupply,
                currentSupply: asset.currentSupply,
                metaInfo: asset.metaInfo
            )
        }
        let assetInfos = assetRecords.map { AssetInfo(asset: $0) }
        snapshot.update(assets: assetInfos)

        if !store("assets", { try storage.update(assets: assetRecords) }) {
            zanoCore.invalidateCache()
        }

        delegate?.assetsDidChange(assets: assetInfos)
    }

    func balancesDidChange(balances: [ZanoCore.AssetBalance]) {
        let balanceRecords = balances.map { balance in
            Balance(
                assetId: balance.assetId,
                total: balance.total,
                unlocked: balance.unlocked,
                awaitingIn: balance.awaitingIn,
                awaitingOut: balance.awaitingOut
            )
        }
        let balanceInfos = balanceRecords.map { BalanceInfo(balance: $0) }
        snapshot.update(balances: balanceInfos)

        if !store("balances", { try storage.update(balances: balanceRecords) }) {
            zanoCore.invalidateCache()
        }

        delegate?.balancesDidChange(balances: balanceInfos)
    }

    func transactionsDidChange(transactions: [ZanoCore.Transaction]) {
        let transactionRecords = transactions.map { tx in
            Transaction(
                hash: tx.hash,
                assetId: tx.assetId,
                type: tx.type,
                blockHeight: tx.blockHeight,
                amount: tx.amount,
                fee: tx.fee,
                isPending: tx.isPending,
                isFailed: tx.isFailed,
                timestamp: tx.timestamp,
                note: tx.note,
                recipientAddress: tx.recipientAddress
            )
        }

        if !store("transactions", { try storage.update(transactions: transactionRecords) }) {
            zanoCore.invalidateCache()
        }

        let transactionInfos = transactionRecords.map { TransactionInfo(transaction: $0) }
        delegate?.transactionsDidChange(transactions: transactionInfos)
    }

    func walletStateDidChange(state: WalletState) {
        if let (walletHeight, daemonHeight) = zanoCore.blockHeights {
            snapshot.update(blockHeights: (wallet: walletHeight, daemon: daemonHeight))
        }

        delegate?.walletStateDidChange(state: state)
    }
}

// MARK: - Static Methods

public extension Kit {
    static func removeAll(except excludedFiles: [String]) throws {
        try FileHandler.removeAll(except: excludedFiles)
    }

    static func isValid(address: String, networkType: NetworkType) -> Bool {
        ZanoCore.isValid(address: address, networkType: networkType)
    }

    static func address(wallet: ZanoWallet) throws -> String {
        try ZanoCore.address(wallet: wallet)
    }

    /// Zano core version compiled into the bundled xcframework, e.g. "2.2.1.505[<commit>]".
    /// Backed by plain_wallet::get_version(), which returns a compile-time constant, so this is
    /// safe to call before any wallet exists.
    static var coreVersion: String {
        // ZANO_PlainWallet_getVersion() returns a heap buffer; nativeString frees it.
        // Never waits for init2 or deinit: "unknown" while the library is busy.
        let version = try? ZanoWalletAPI.lockedIfFree { try nativeString { ZANO_PlainWallet_getVersion() } }
        return (version ?? nil) ?? "unknown"
    }
}

// MARK: - Errors

public enum ZanoKitError: Error {
    case invalidWalletId
    case invalidSeed
    case notImplemented
}

/// Fixed texts: safe to show and to log.
extension ZanoKitError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidWalletId: return "The wallet id is not valid"
        case .invalidSeed: return "The wallet seed is not valid"
        case .notImplemented: return "Not supported"
        }
    }
}

// MARK: - Delegate Protocol

public protocol ZanoKitDelegate: AnyObject {
    func assetsDidChange(assets: [AssetInfo])
    func balancesDidChange(balances: [BalanceInfo])
    func transactionsDidChange(transactions: [TransactionInfo])
    func walletStateDidChange(state: WalletState)
}
