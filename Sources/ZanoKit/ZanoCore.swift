import Combine
import Foundation
import HsToolKit

class ZanoCore {
    weak var delegate: ZanoCoreDelegate?

    // Serial: delegate callbacks must never overlap - downstream Rx subjects are not
    // built for concurrent emission, and ordering must be predictable.
    private let globalEventQueue = DispatchQueue(label: "io.horizontalsystems.zano_kit.event_queue", qos: .utility)
    private let walletQueue = DispatchQueue(label: "io.horizontalsystems.zano_kit.wallet_queue", qos: .utility)

    private var wallet: ZanoWallet
    private var stateManager: SyncStateManager
    private var networkType: NetworkType = .mainnet
    private let logger: Logger?
    private let api: ZanoWalletAPI
    private let walletPath: String
    private let walletPassword: String
    private let workingDir: String
    private let zanoCoreLogLevel: Int32
    // Captured at init: `wallet` is cleared after the first open, so it cannot be compared with
    // the stored value later. Only touched on the lifecycle queue (start).
    private let creationTimestamp: UInt64?
    private var storedCreationTimestamp: UInt64?
    private let onFirstRestore: ((UInt64) -> Void)?

    // Zano uses wallet_id (int64) instead of pointer. Only touched on walletQueue.
    private var walletId: Int64?
    private var startError: WalletStateError?
    let daemonAddress: String

    // Set while the wallet is closed. Every start of the poll checks it in startServicesIfAllowed
    // while holding the lock. Lock order: servicesStateLock, then the SyncStateManager lock.
    private let servicesStateLock = NSLock()
    private var servicesStopped = false

    // Guards the cached values below: they are used from the wallet, lifecycle, event and client queues.
    private let cacheLock = NSLock()

    // In-memory map of sent transfer info keyed by txHash.
    // Kit populates this from GRDB on init and updates it after each send.
    private var sentTransfersMap: [String: SendResult] = [:]

    // The last reported values.
    private var assets: [Asset] = []
    private var balances: [AssetBalance] = []
    private var transactions: [Transaction] = []
    private var _walletAddress = ""

    private func withCache<T>(_ body: () -> T) -> T {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return body()
    }

    func setSentTransfers(_ transfers: [SendResult]) {
        withCache {
            sentTransfersMap = transfers.reduce(into: [:]) { $0[$1.txHash] = $1 }
        }
    }

    private func sentTransfer(txHash: String) -> SendResult? {
        withCache { sentTransfersMap[txHash] }
    }

    // An empty address never replaces a known one.
    private func update(walletAddress: String) {
        guard !walletAddress.isEmpty else { return }
        withCache { _walletAddress = walletAddress }
    }

    var walletAddress: String {
        withCache { _walletAddress }
    }

    /// Makes the next refresh report all values even when they did not change. Called when the
    /// reported values were not stored. Balances stay readable for `getBalance`.
    func invalidateCache() {
        withCache { cacheInvalidated = [.assets, .balances, .transactions] }
    }

    private enum CachedValue {
        case assets, balances, transactions
    }

    private var cacheInvalidated: Set<CachedValue> = []

    // Asset ids not yet confirmed in the wallet's local whitelist this session.
    // assets_whitelist_add resolves the descriptor from the daemon, so attempts only make
    // sense once the connection is up; failed ids are retried on later sync-state emissions.
    // Successful adds persist in the wallet file.
    private let pinLock = NSLock()
    private var pendingPinAssetIds: Set<String> = []
    private var pinInProgress = false
    private let pinnedAssetIds: [String]

    /// Update assets only if changed, then notify delegate
    private func updateAssets(_ newAssets: [Asset]) {
        // Enqueued under the lock: reports from the lifecycle and wallet queues keep their order.
        withCache {
            guard assets != newAssets || cacheInvalidated.contains(.assets) else { return }
            assets = newAssets
            cacheInvalidated.remove(.assets)

            globalEventQueue.async { [weak self] in
                self?.delegate?.assetsDidChange(assets: newAssets)
            }
        }
    }

    /// Update balances only if changed, then notify delegate
    private func updateBalances(_ newBalances: [AssetBalance]) {
        // Enqueued under the lock: reports from the lifecycle and wallet queues keep their order.
        withCache {
            guard balances != newBalances || cacheInvalidated.contains(.balances) else { return }
            balances = newBalances
            cacheInvalidated.remove(.balances)

            globalEventQueue.async { [weak self] in
                self?.delegate?.balancesDidChange(balances: newBalances)
            }
        }
    }

    /// Update transactions only if changed, then notify delegate
    private func updateTransactions(_ newTransactions: [Transaction]) {
        // Enqueued under the lock: reports from the lifecycle and wallet queues keep their order.
        withCache {
            guard transactions != newTransactions || cacheInvalidated.contains(.transactions) else { return }
            transactions = newTransactions
            cacheInvalidated.remove(.transactions)

            globalEventQueue.async { [weak self] in
                self?.delegate?.transactionsDidChange(transactions: newTransactions)
            }
        }
    }

    var state: WalletState {
        stateManager.state
    }

    var blockHeights: (UInt64, UInt64)? {
        stateManager.blockHeights
    }

    init(wallet: ZanoWallet, walletPath: String, workingDir: String, walletPassword: String, daemonAddress: String, networkType: NetworkType, reachabilityManager: ReachabilityManager, logger: Logger?, zanoCoreLogLevel: Int32?, storedCreationTimestamp: UInt64?, pinnedAssetIds: [String], onFirstRestore: ((UInt64) -> Void)?) throws {
        self.wallet = wallet
        self.walletPath = walletPath
        self.workingDir = workingDir
        self.walletPassword = walletPassword
        self.daemonAddress = daemonAddress
        self.networkType = networkType
        self.logger = logger
        self.zanoCoreLogLevel = zanoCoreLogLevel ?? 0
        creationTimestamp = wallet.creationTimestamp
        self.storedCreationTimestamp = storedCreationTimestamp
        self.pinnedAssetIds = pinnedAssetIds
        self.onFirstRestore = onFirstRestore
        api = ZanoWalletAPI(logger: logger)

        stateManager = try SyncStateManager(api: api, logger: logger, restoreHeight: wallet.restoreHeight(), reachabilityManager: reachabilityManager)

        stateManager.onSyncStateChanged = { [weak self] state in
            self?.onSyncStateChanged(state)
        }

        stateManager.onSyncedPoll = { [weak self] in
            self?.refresh() // refresh() dispatches onto walletQueue itself
        }

        stateManager.onBlockHeightsChanged = { [weak self] in
            self?.globalEventQueue.async { [weak self] in
                guard let self else { return }
                delegate?.walletStateDidChange(state: state)
            }
        }

        // The address is reported again when the wallet opens.
        do {
            _walletAddress = try Self.address(wallet: wallet)
        } catch {
            logger?.storageError(error, context: "address")
        }
    }

    deinit {
        wallet.clear()
    }

    /// False once the secret was cleared after the first open: the wallet files must then stay,
    /// because a restore is not possible until the kit is created again with the seed.
    var canRestore: Bool {
        !wallet.isCleared
    }

    // MARK: - Wallet Operations

    // Only touched on the lifecycle queue (start and stop).
    private var libraryInitialized = false

    private func initializeLibrary() throws {
        // Set first: an init that throws halfway must still be shut down. A deinit of a library
        // that is not initialised returns normally (checked on the simulator).
        libraryInitialized = true
        _ = try api.initLibrary(daemonAddress: daemonAddress, workingDir: workingDir, logLevel: zanoCoreLogLevel)
    }

    // Also closes a wallet that opened but whose response could not be read: without its id it
    // cannot be closed alone.
    private func deinitializeLibrary() {
        guard libraryInitialized else { return }
        libraryInitialized = false
        api.deinitLibrary()
    }

    private func openOrRestoreWallet() throws {
        let walletExists = try api.walletExists(path: walletPath)

        let resultJson: String?

        if walletExists {
            logger?.debug("Opening wallet")
            resultJson = try api.openWallet(path: walletPath, password: walletPassword)
        } else {
            logger?.debug("Restoring wallet")

            guard canRestore else {
                throw ZanoCoreError.seedRequired
            }

            switch wallet {
            case let .bip39(words, passphrase, creationTimestamp):
                resultJson = try restoreFromBip39(words: words, passphrase: passphrase, creationTimestamp: creationTimestamp)

            case let .legacy(words, passphrase):
                resultJson = try api.restoreWallet(
                    seed: words.joined(separator: " "),
                    path: walletPath,
                    password: walletPassword,
                    passphrase: passphrase
                )
            }
        }

        guard let json = resultJson else {
            throw ZanoCoreError.walletRecoveryFailed("No response from wallet")
        }

        // Parse the response to get wallet_id and address
        guard let data = json.data(using: .utf8),
              let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = response["result"] as? [String: Any]
        else {
            // Check for error
            if let error = api.parseResponse(json).error {
                // The code only: the message can contain the wallet path.
                throw ZanoCoreError.walletRecoveryFailed("The wallet could not be \(walletExists ? "opened" : "restored") (error \(error.code))")
            }
            throw ZanoCoreError.walletRecoveryFailed("Failed to parse wallet response")
        }

        guard let walletIdValue = result["wallet_id"] as? Int64 else {
            throw ZanoCoreError.walletRecoveryFailed("No wallet_id in response")
        }

        if let creationTimestamp {
            if walletExists, let stored = storedCreationTimestamp {
                if stored != creationTimestamp {
                    if canRestore {
                        api.closeWallet(walletId: walletIdValue)
                        throw ZanoCoreError.restoreHeightDontMatch
                    }

                    // The seed was cleared after the first open, so a restore is not possible
                    // now: the readable wallet is used, and a new kit restores it.
                    logger?.warning("Creation timestamp differs; kept until the seed is loaded again")
                }
            } else {
                storedCreationTimestamp = creationTimestamp
                onFirstRestore?(creationTimestamp)
            }
        }

        // Before the wallet id is published: a refresh can run as soon as it is, and its balances
        // must come after these open-time ones.
        if let wi = result["wi"] as? [String: Any],
           let address = wi["address"] as? String
        {
            update(walletAddress: address)

            if let balancesArray = wi["balances"] as? [[String: Any]] {
                parseBalancesResponse(balancesArray)
            }
        }

        walletQueue.sync { walletId = walletIdValue }

        wallet.clear()
        logger?.debug("Wallet opened with id: \(walletIdValue)")
    }

    private func restoreFromBip39(words: [String], passphrase: String, creationTimestamp: UInt64) throws -> String? {
        // Derive 32-byte secret from BIP39 mnemonic
        let secretDerivation = try secretDerivationFromBip39(mnemonic: words, passphrase: passphrase)

        // Build params for restore_from_derivations
        let params: [String: Any] = [
            "pass": walletPassword,
            "path": walletPath,
            "secret_derivation": secretDerivation,
            "is_auditable": false,
            "creation_timestamp": creationTimestamp,
        ]

        guard let jsonData = try? JSONSerialization.data(withJSONObject: params, options: .sortedKeys),
              let jsonString = String(data: jsonData, encoding: .utf8)
        else {
            throw ZanoCoreError.walletRecoveryFailed("Failed to build restore params")
        }

        return try api.syncCall(
            method: "restore_from_derivations",
            instanceId: 0,
            params: jsonString
        )
    }

    private func parseBalancesResponse(_ balancesArray: [[String: Any]]) {
        var parsedAssets: [Asset] = []
        var parsedBalances: [AssetBalance] = []

        for balanceInfo in balancesArray {
            guard let assetInfo = balanceInfo["asset_info"] as? [String: Any],
                  let assetId = assetInfo["asset_id"] as? String
            else {
                continue
            }

            // Parse asset info
            let ticker = assetInfo["ticker"] as? String ?? ""
            let fullName = assetInfo["full_name"] as? String ?? ""
            let decimalPoint = assetInfo["decimal_point"] as? Int ?? 12
            let totalMaxSupply = (assetInfo["total_max_supply"] as? NSNumber)?.uint64Value ?? 0
            let currentSupply = (assetInfo["current_supply"] as? NSNumber)?.uint64Value ?? 0
            let metaInfo = assetInfo["meta_info"] as? String

            let asset = Asset(
                assetId: assetId,
                ticker: ticker,
                fullName: fullName,
                decimalPoint: decimalPoint,
                totalMaxSupply: totalMaxSupply,
                currentSupply: currentSupply,
                metaInfo: metaInfo
            )
            parsedAssets.append(asset)

            // Parse balance
            let total = Self.clampedAmount(balanceInfo["total"])
            let unlocked = Self.clampedAmount(balanceInfo["unlocked"])
            let awaitingIn = Self.clampedAmount(balanceInfo["awaiting_in"])
            let awaitingOut = Self.clampedAmount(balanceInfo["awaiting_out"])

            let balance = AssetBalance(
                assetId: assetId,
                total: total,
                unlocked: unlocked,
                awaitingIn: awaitingIn,
                awaitingOut: awaitingOut
            )
            parsedBalances.append(balance)
        }

        updateAssets(parsedAssets)
        updateBalances(parsedBalances)
    }

    // MARK: - Asset Whitelist

    /// Adds an asset to the wallet's local whitelist, resolving its descriptor from the daemon.
    /// Local-whitelist assets stay visible in getbalance even when the wallet's runtime fetch of
    /// the global whitelist (api.zano.org) fails. Successful adds persist in the wallet file.
    /// Serialized on walletQueue so it cannot race stop(), which takes the wallet id under the
    /// same queue before closing.
    func addAssetToWhitelist(assetId: String) throws -> Asset? {
        try walletQueue.sync {
            try _addAssetToWhitelist(assetId: assetId)
        }
    }

    // Unqueued core for callers already on walletQueue (the pin loop).
    private func _addAssetToWhitelist(assetId: String) throws -> Asset? {
        guard let wid = walletId else {
            throw ZanoCoreError.walletNotInitialized
        }

        let (result, error) = try api.parseResponse(api.invoke(walletId: wid, method: "assets_whitelist_add", params: ["asset_id": assetId]))

        if let error {
            throw ZanoCoreError.walletStatusError("Error \(error.code)")
        }

        guard let result else {
            throw ZanoCoreError.walletStatusError("Empty assets_whitelist_add response")
        }

        if let status = result["status"] as? String, status != "OK" {
            throw ZanoCoreError.walletStatusError("assets_whitelist_add status: \(status)")
        }

        guard let descriptor = result["asset_descriptor"] as? [String: Any] else {
            return nil
        }

        return Asset(
            assetId: assetId,
            ticker: descriptor["ticker"] as? String ?? "",
            fullName: descriptor["full_name"] as? String ?? "",
            decimalPoint: descriptor["decimal_point"] as? Int ?? 12,
            totalMaxSupply: (descriptor["total_max_supply"] as? NSNumber)?.uint64Value ?? 0,
            currentSupply: (descriptor["current_supply"] as? NSNumber)?.uint64Value ?? 0,
            metaInfo: descriptor["meta_info"] as? String
        )
    }

    func removeAssetFromWhitelist(assetId: String) throws {
        try walletQueue.sync {
            guard let wid = walletId else {
                throw ZanoCoreError.walletNotInitialized
            }

            let (_, error) = try api.parseResponse(api.invoke(walletId: wid, method: "assets_whitelist_remove", params: ["asset_id": assetId]))
            if let error {
                throw ZanoCoreError.walletStatusError("Error \(error.code)")
            }
        }
    }

    /// Queues an asset id for pinning with the same retry semantics as the initial list:
    /// attempted now and re-attempted on later sync-state emissions until the daemon confirms.
    func pinAssetToWhitelist(assetId: String) {
        pinLock.lock()
        pendingPinAssetIds.insert(assetId)
        pinLock.unlock()

        pinAssetsToWhitelist()
    }

    private func pinAssetsToWhitelist() {
        pinLock.lock()
        let shouldRun = !pendingPinAssetIds.isEmpty && !pinInProgress
        if shouldRun { pinInProgress = true }
        pinLock.unlock()

        guard shouldRun else { return }

        walletQueue.async { [weak self] in
            guard let self else { return }
            defer {
                pinLock.lock()
                pinInProgress = false
                pinLock.unlock()
            }

            pinLock.lock()
            let snapshot = Array(pendingPinAssetIds)
            pinLock.unlock()

            for assetId in snapshot {
                do {
                    _ = try _addAssetToWhitelist(assetId: assetId)
                    pinLock.lock()
                    pendingPinAssetIds.remove(assetId)
                    pinLock.unlock()
                } catch {
                    logger?.nativeError(error, context: "pinAsset")
                }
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
            pinAssetsToWhitelist()
            walletQueue.async { [weak self] in
                self?._refresh()
                self?.storeWallet()
            }

        case .syncing:
            pinAssetsToWhitelist()
            if stateManager.chunkOfBlocksSynced {
                walletQueue.async { [weak self] in
                    self?._refresh()
                    self?.storeWallet()
                    // Advance the checkpoint on every attempt, not only on a successful store.
                    // Gating it on success sounds safer but latches chunkOfBlocksSynced true
                    // whenever a store keeps failing, and during .syncing the state changes on
                    // nearly every 5s poll — so each poll would re-run getbalance plus a full
                    // get_recent_txs_and_info(count: 1000) and delete-all/reinsert, with no
                    // backoff, indefinitely. Nothing is persisted during a long refresh either
                    // way (the core BUSY-rejects the store), so gating buys no durability; it
                    // only trades a bounded 2000-block retry for an unbounded hot loop.
                    self?.stateManager.walletStored()
                }
            }

        case let .idle(daemonReachable):
            if daemonReachable {
                handleDaemonReachable()
            } else {
                stopWalletServices()
            }
        }
    }

    // nil when the call failed: the caller keeps its previous values.
    private func read(_ method: String, walletId: Int64, params: [String: Any]? = nil) -> String? {
        do {
            return try api.invoke(walletId: walletId, method: method, params: params)
        } catch {
            logger?.nativeError(error, context: method)
            return nil
        }
    }

    /// Best effort: the core rejects the store with BUSY during a long refresh, so a call is
    /// not a guaranteed checkpoint.
    private func storeWallet() {
        guard let wid = walletId else { return }

        let (_, error) = api.parseResponse(read("store", walletId: wid))
        if let error {
            logger?.debug("Store wallet failed: \(error.code)")
        }
    }

    func updateBalance() {
        guard let wid = walletId else { return }

        // The core rejects every wallet JSON-RPC with BUSY while a long refresh is in progress,
        // so this call cannot succeed — skip it rather than spend a round trip. SyncStateManager
        // fires a refresh on the falling edge of isInLongRefresh, which is the first moment the
        // balance is actually readable.
        if stateManager.isInLongRefresh {
            return
        }

        guard let resultJson = read("getbalance", walletId: wid) else { return }

        let (result, _) = api.parseResponse(resultJson)
        guard let result else { return }

        if let balancesArray = result["balances"] as? [[String: Any]] {
            parseBalancesResponse(balancesArray)
        }
    }

    func fetchTransactions() {
        guard let wid = walletId else { return }

        // Same BUSY rejection as updateBalance() — see the comment there.
        if stateManager.isInLongRefresh {
            logger?.debug("Skipping fetch transactions - wallet is in long refresh")
            return
        }

        let params: [String: Any] = [
            "offset": 0,
            "count": 1000,
            "update_provision_info": true,
        ]

        // v3: the v1 call is legacy — its entries carry only the native-coin amount/is_income
        // and no per-asset subtransfers, so confidential asset transfers are invisible.
        guard let resultJson = read("get_recent_txs_and_info3", walletId: wid, params: params) else {
            logger?.debug("Fetch transactions: no response (wallet may be busy)")
            return
        }

        let (result, error) = api.parseResponse(resultJson)

        if let error {
            logger?.debug("Fetch transactions error: \(error.code)")
            return
        }

        guard let result else {
            // No result might just mean no transactions yet
            return
        }

        var fetchedTransactions: [Transaction] = []

        if let transfers = result["transfers"] as? [[String: Any]] {
            for tx in transfers {
                guard let txHash = tx["tx_hash"] as? String else { continue }

                let fee = (tx["fee"] as? NSNumber)?.uint64Value ?? 0
                let height = (tx["height"] as? NSNumber)?.uint64Value ?? 0
                let timestamp = tx["timestamp"] as? Int ?? 0
                let comment = (tx["comment"] as? String).flatMap { $0.isEmpty ? nil : $0 }

                // Determine remote address; fall back to cached info for transactions we sent
                var remoteAddress: String?
                if let remoteAddresses = tx["remote_addresses"] as? [String], !remoteAddresses.isEmpty {
                    remoteAddress = remoteAddresses.first
                }
                if remoteAddress == nil {
                    remoteAddress = sentTransfer(txHash: txHash)?.address
                }

                // Track how many records this transaction contributes (used below for self-send synthesis)
                var txRecordsCreated = 0

                // Parse subtransfers for multi-asset support.
                //
                // The core groups amounts by payment id first and by asset second, so they arrive
                // as subtransfers_by_pid[].subtransfers[]. wallet_transfer_info carries no flat
                // "subtransfers", "amount" or "is_income" at all (see its KV_SERIALIZE map in
                // wallet_public_structs_defs.h), so reading tx["subtransfers"] always missed and
                // every transfer fell through to the fallback below — which hardcodes the native
                // asset id, making FUSD and every other asset invisible in history.
                //
                // Payment ids are flattened away here because Transaction has nowhere to put one;
                // the amounts, which are what history renders, are identical either way.
                var subtransfers: [[String: Any]] = []
                if let byPid = tx["subtransfers_by_pid"] as? [[String: Any]] {
                    for group in byPid {
                        if let subs = group["subtransfers"] as? [[String: Any]] {
                            subtransfers.append(contentsOf: subs)
                        }
                    }
                } else if let flat = tx["subtransfers"] as? [[String: Any]] {
                    // Older cores served a flat list; keep reading it so a downgrade still works.
                    subtransfers = flat
                }

                // v3 has no top-level is_income; mirror the legacy semantic (the native
                // subtransfer's flag), falling back to the top-level field for old cores.
                let nativeSubtransfer = subtransfers.first { subtransfer in
                    let assetId = subtransfer["asset_id"] as? String
                    return assetId == nil || assetId!.isEmpty || assetId == ZanoAssetId
                }
                let isIncome = nativeSubtransfer?["is_income"] as? Bool ?? (tx["is_income"] as? Bool ?? false)

                // Merge legs by asset, netting opposing directions, before creating records.
                // Transaction's primary key is (hash, assetId), so the same asset appearing
                // twice — under two payment ids, or as an income/outgoing pair — would produce
                // two records with the same key: the delegate would show both while the storage
                // layer's onConflict .replace kept only the last, under-reporting history and
                // diverging from the in-memory list after a restart. Signed, clamped arithmetic
                // throughout: amounts are daemon-supplied and anyone can issue an asset, so an
                // oversized value must not trap the sync poll. Counts here are tiny, so the
                // linear lookup is cheaper than building a dictionary and re-sorting.
                var legs: [(assetId: String, amount: Int64)] = []
                for subtransfer in subtransfers {
                    let assetId = subtransfer["asset_id"] as? String ?? ZanoAssetId
                    let amount = Int64(clamping: (subtransfer["amount"] as? NSNumber)?.uint64Value ?? 0)
                    // Each subtransfer can have its own is_income flag
                    let legIsIncome = subtransfer["is_income"] as? Bool ?? isIncome
                    let signedAmount = legIsIncome ? amount : -amount

                    if let idx = legs.firstIndex(where: { $0.assetId == assetId }) {
                        let (sum, overflow) = legs[idx].amount.addingReportingOverflow(signedAmount)
                        legs[idx].amount = overflow ? (signedAmount > 0 ? .max : .min) : sum
                    } else {
                        legs.append((assetId, signedAmount))
                    }
                }

                if !legs.isEmpty {
                    for leg in legs {
                        let assetId = leg.assetId
                        let subtransferIsIncome = leg.amount > 0

                        // A zero net means everything that left came back to this wallet; drop
                        // the leg so txRecordsCreated stays 0 and the employed_entries self-send
                        // synthesis below can classify the transaction.
                        if leg.amount == 0 {
                            continue
                        }

                        let amount = leg.amount.magnitude

                        // Skip fee subtransfer — the ZANO fee always appears as an outgoing subtransfer
                        // equal to the fee amount. We skip it since fee is tracked in the fee field.
                        // For self-sends this is the ONLY subtransfer; the sentToSelf record is
                        // synthesized below from sentTransfers.
                        if !subtransferIsIncome, assetId == ZanoAssetId, amount == fee {
                            continue
                        }

                        let subtransferType: TransactionType = subtransferIsIncome ? .incoming : .outgoing

                        // For regular outgoing native ZANO, subtract fee to get the net sent amount.
                        // For all other cases use the amount as-is.
                        //
                        // Clamped Int64 math: an outgoing native leg smaller than the fee, or an
                        // amount above Int64.max, must not trap and crash the sync poll on
                        // walletQueue. Only the fee-inclusive leg should exceed the fee, but
                        // malformed or unexpected groupings must not be fatal.
                        let storedAmount: Int64
                        if !subtransferIsIncome, assetId == ZanoAssetId {
                            storedAmount = Int64(clamping: amount) - Int64(clamping: fee)
                        } else {
                            storedAmount = Int64(clamping: amount)
                        }

                        fetchedTransactions.append(Transaction(
                            hash: txHash,
                            assetId: assetId,
                            type: subtransferType,
                            blockHeight: height,
                            amount: storedAmount,
                            fee: fee,
                            isPending: height == 0,
                            isFailed: false,
                            timestamp: timestamp,
                            note: comment,
                            recipientAddress: remoteAddress
                        ))
                        txRecordsCreated += 1
                    }
                } else if tx["subtransfers_by_pid"] == nil, tx["subtransfers"] == nil {
                    // Legacy shape only. Guarded on the keys being absent rather than on the
                    // flattened list being empty: a transfer that carries subtransfers_by_pid but
                    // yields no legs (empty array, or groups without the inner key) would
                    // otherwise land here and read tx["amount"]/tx["is_income"], which this core
                    // never serializes — fabricating a phantom outgoing record of -fee and, via
                    // txRecordsCreated, suppressing the employed_entries self-send synthesis that
                    // should handle exactly that case.
                    let type: TransactionType = isIncome ? .incoming : .outgoing
                    let storedAmount = Self.legacyAmount(tx["amount"], fee: fee, isIncome: isIncome)

                    fetchedTransactions.append(Transaction(
                        hash: txHash,
                        assetId: ZanoAssetId,
                        type: type,
                        blockHeight: height,
                        amount: storedAmount,
                        fee: fee,
                        isPending: height == 0,
                        isFailed: false,
                        timestamp: timestamp,
                        note: comment,
                        recipientAddress: remoteAddress
                    ))
                    txRecordsCreated += 1
                }

                // A structured transfer can still yield zero records (empty by-pid groups, or
                // every leg netted or fee-skipped away). Outgoing ones are rescued by the
                // employed_entries synthesis below; an incoming one has no rescue and would
                // silently vanish from history, so leave a trace.
                if txRecordsCreated == 0, isIncome {
                    logger?.warning("An incoming transfer yielded no history records (no usable subtransfer legs)")
                }

                // Detect self-sends where remote_addresses is absent and sentTransfers is empty
                // (e.g. after app restart). For CA self-sends the API omits remote_addresses and
                // places no CA entry in subtransfers — but employed_entries shows CA received == CA spent
                // (net = 0), which is only possible when all funds returned to the same wallet.
                if txRecordsCreated == 0, !isIncome, let employed = tx["employed_entries"] as? [String: Any],
                   let selfSend = Self.selfSendTransaction(
                       txHash: txHash,
                       employedEntries: employed,
                       fee: fee,
                       height: height,
                       timestamp: timestamp,
                       comment: comment,
                       sentTransfer: sentTransfer(txHash: txHash),
                       walletAddress: walletAddress
                   )
                {
                    fetchedTransactions.append(selfSend)
                }
            }
        }

        updateTransactions(fetchedTransactions.sorted { $0.timestamp > $1.timestamp })
    }

    /// The only place that starts the poll. Runs on walletQueue, where walletId is valid, and holds
    /// servicesStateLock from the check to the end of the start: the start either completes before
    /// stop() sets the flag, and is then drained, or does not happen.
    private func startServicesIfAllowed(walletId: Int64) {
        servicesStateLock.lock()
        defer { servicesStateLock.unlock() }

        guard !servicesStopped else { return }

        stateManager.start(walletId: walletId)
    }

    private var areWalletServicesAllowed: Bool {
        servicesStateLock.lock()
        defer { servicesStateLock.unlock() }
        return !servicesStopped
    }

    private func set(servicesStopped: Bool) {
        servicesStateLock.lock()
        self.servicesStopped = servicesStopped
        servicesStateLock.unlock()
    }

    // Must run on walletQueue.
    private func startWalletServices() {
        guard let walletId, areWalletServicesAllowed else { return }

        // Before the lock is taken in startServicesIfAllowed: the state callback must never run
        // while it is held.
        stateManager.set(state: .connecting(waiting: false))
        startServicesIfAllowed(walletId: walletId)
    }

    // Called on the state queue, so it must not wait for walletQueue.
    private func handleDaemonReachable() {
        walletQueue.async { [weak self] in
            guard let self else { return }

            // The daemon became unreachable again while this was waiting for the queue.
            if case .idle(daemonReachable: false) = state { return }

            if walletId == nil, let startError {
                // The wallet did not open: `.idle` would hide that.
                stateManager.set(state: .notSynced(error: startError))
            } else {
                startWalletServices()
            }
        }
    }

    private func stopWalletServices() {
        stateManager.stop()
    }

    // MARK: - Public Methods

    func setConnectingState(waiting: Bool) {
        stateManager.set(state: .connecting(waiting: waiting))
    }

    func setStartError(_ error: Error) {
        // Shown to the user: the fixed text of the kit's own errors, otherwise the sanitised
        // description. Storage and file errors carry SQL and paths, and paths hold the wallet id.
        let text = error is ZanoCoreError || error is ZanoKitError ? error.localizedDescription : SanitizedError.description(of: error)
        let startError = WalletStateError.startError(text)
        walletQueue.sync { self.startError = startError }
        stateManager.set(state: .notSynced(error: startError))
    }

    func start() throws {
        set(servicesStopped: false)
        walletQueue.sync { startError = nil }

        // A restart after a failed start must not initialise the library a second time.
        deinitializeLibrary()

        do {
            try initializeLibrary()
            try openOrRestoreWallet()
        } catch {
            deinitializeLibrary()
            throw error
        }

        pinLock.lock()
        pendingPinAssetIds = Set(pinnedAssetIds)
        pinLock.unlock()

        stateManager.validateReachable()
        walletQueue.sync { startWalletServices() }
    }

    func stop() {
        // From here on nothing can start the poll again. The flag's lock is released before
        // draining, because the callbacks being drained take it.
        set(servicesStopped: true)

        // Wait for any in-flight state poll to leave the C API before tearing the
        // library down; the flag-based stop alone cannot guarantee that, and
        // ZANO_PlainWallet_deinit destroys the wallets manager under any call still
        // executing inside it.
        stateManager.stopAndDrain()

        // Take the wallet id on the wallet queue: refreshes queued after this see
        // nil and skip, and an in-flight refresh completes before we close.
        let wid: Int64? = walletQueue.sync {
            let wid = walletId
            walletId = nil
            return wid
        }

        if let wid {
            api.closeWallet(walletId: wid)
        }

        // Also after a failed start, when no wallet is open.
        deinitializeLibrary()
    }

    func refresh() {
        walletQueue.async { [weak self] in
            self?._refresh()
        }
    }

    private func _refresh() {
        updateBalance()
        fetchTransactions()
    }

    // MARK: - Send Transaction

    // Serialized on walletQueue, so that the wallet cannot be closed while it is sending.
    func send(to address: String, assetId: String = ZanoAssetId, amount: UInt64, fee: UInt64, mixin: Int = 10, comment: String?) throws -> SendResult {
        try walletQueue.sync {
            try _send(to: address, assetId: assetId, amount: amount, fee: fee, mixin: mixin, comment: comment)
        }
    }

    private func _send(to address: String, assetId: String, amount: UInt64, fee: UInt64, mixin: Int, comment: String?) throws -> SendResult {
        guard let wid = walletId else {
            throw ZanoCoreError.walletNotInitialized
        }

        // Build destination with asset_id
        var destination: [String: Any] = [
            "address": address,
            "amount": amount,
        ]

        // Only include asset_id if not native ZANO
        if assetId != ZanoAssetId {
            destination["asset_id"] = assetId
        }

        // Build the transfer params
        var transferParams: [String: Any] = [
            "destinations": [destination],
            "fee": fee,
            "mixin": mixin,
        ]

        // Add comment if provided
        if let comment, !comment.isEmpty {
            transferParams["comment"] = comment
        }

        let response: String?
        do {
            response = try api.invoke(walletId: wid, method: "transfer", params: transferParams)
        } catch ZanoCoreError.nativeException {
            // The exception may have been raised after the transaction was relayed, so this is not
            // a plain failure.
            logger?.error("Transfer: native exception")
            throw maybeSent()
        }

        // Parsed once. Without a readable answer the transfer may still have been relayed.
        guard let data = response?.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            logger?.error("Transfer: no readable response")
            throw maybeSent()
        }

        if let error = json["error"] as? [String: Any] {
            let code = error["code"] as? Int ?? -1
            let message = error["message"] as? String ?? ""

            if let matchedError = ZanoCoreError.match(message) {
                throw matchedError
            }

            // Only errors raised before the relay are plain failures.
            if let failure = Self.preRelayFailure(message: message) {
                throw failure
            }

            // The code only: the message can carry addresses and amounts.
            logger?.error("Transfer: error \(code)")
            throw maybeSent()
        }

        guard let result = json["result"] as? [String: Any], let txHash = result["tx_hash"] as? String else {
            logger?.error("Transfer: no transaction hash in the response")
            throw maybeSent()
        }

        let sendResult = SendResult(txHash: txHash, assetId: assetId, amount: amount, address: address)
        withCache { sentTransfersMap[txHash] = sendResult }

        // Refresh to update balance and transactions
        refresh()

        return sendResult
    }

    /// The transfer errors known to be raised while the transaction is built, before anything is
    /// relayed. The wallet RPC of the bundled library writes "NAME: details" or "NAME - details"
    /// (the literals "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: " and
    /// "WALLET_RPC_ERROR_CODE_WRONG_ADDRESS - ..." are in its strings); the plain wallet answers
    /// with the bare name. A GENERIC_TRANSFER_ERROR carries the wallet's own error name after it,
    /// matched with or without a separator, and only by its exact name. Every other error,
    /// TX_REJECTED, DAEMON_IS_BUSY, DISCONNECTED, TX_FREEZE_PERIOD (the daemon's answer to the
    /// relay) and a GENERIC_TRANSFER_ERROR with an unknown name included, may come after the relay
    /// and is reported as possibly sent. The numeric code is not matched: the names are the ones
    /// in the library, the numbers could not be checked against it.
    static func preRelayFailure(message: String) -> ZanoCoreError? {
        let generic = "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR"
        if message.hasPrefix(generic) {
            let rest = message.dropFirst(generic.count).drop { separators.contains($0) }
            return definiteFailures[String(leadingName(rest))]
        }

        // The whole name only: the next character must be a separator, or the message ends.
        for (name, failure) in rpcDefiniteFailures where message.hasPrefix(name) {
            let next = message.dropFirst(name.count).first
            return next.map { separators.contains($0) } ?? true ? failure : nil
        }

        return definiteFailures[String(leadingName(message[...]))]
    }

    /// What may follow an error name.
    private static let separators: Set<Character> = [":", " ", "-", ","]

    private static func leadingName(_ text: Substring) -> Substring {
        text.prefix { !separators.contains($0) }
    }

    private static let notEnoughMoney = ZanoCoreError.transactionSendFailed("Not enough funds for the amount and the fee")
    private static let wrongAddress = ZanoCoreError.transactionSendFailed("The address is not valid")
    private static let notEnoughOutputs = ZanoCoreError.transactionSendFailed("Not enough outputs to build the transaction")
    private static let notCreated = ZanoCoreError.transactionSendFailed("The transaction could not be created")

    /// The wallet RPC names, matched as the first word of the message: none is a prefix of another.
    private static let rpcDefiniteFailures: [(String, ZanoCoreError)] = [
        ("WALLET_RPC_ERROR_CODE_NOT_ENOUGH_MONEY", notEnoughMoney),
        ("WALLET_RPC_ERROR_CODE_WRONG_ADDRESS", wrongAddress),
        ("WALLET_RPC_ERROR_CODE_WRONG_MIXINS_FOR_AUDITABLE_WALLET", notEnoughOutputs),
        ("WALLET_RPC_ERROR_CODE_WRONG_ARGUMENT", notCreated),
        ("WALLET_RPC_ERROR_CODE_WRONG_PAYMENT_ID", notCreated),
        ("API_RETURN_CODE_WALLET_FEE_TOO_LOW", .transactionSendFailed("The fee is too low")),
    ]

    /// The wallet's own error names, matched exactly: leading a message, or after a
    /// GENERIC_TRANSFER_ERROR.
    private static let definiteFailures: [String: ZanoCoreError] = [
        "NOT_ENOUGH_MONEY": notEnoughMoney,
        "WRONG_ADDRESS": wrongAddress,
        "BAD_ARG_INVALID_ADDRESS": wrongAddress,
        "NOT_ENOUGH_OUTPUTS_FOR_MIXING": notEnoughOutputs,
        "TX_IS_TOO_BIG": .transactionSendFailed("The transaction is too big"),
        "BAD_ARG": notCreated,
        "BAD_ARG_EMPTY_DESTINATIONS": notCreated,
        "BAD_ARG_INVALID_JSON": notCreated,
        "BAD_ARG_UNKNOWN_DECIMAL_POINT": notCreated,
        "BAD_ARG_WRONG_AMOUNT": notCreated,
        "BAD_ARG_WRONG_PAYMENT_ID": notCreated,
    ]

    // The refresh shows the transaction if it was sent.
    private func maybeSent() -> ZanoCoreError {
        refresh()
        return .transactionCommitFailed("The transaction may have been sent. Check the transaction list before sending again.")
    }

    // MARK: - Balance Helpers

    func getBalance(forAssetId assetId: String) -> AssetBalance? {
        // After any refresh that is already running, so that "send all" uses its result.
        walletQueue.sync {
            withCache { balances.first { $0.assetId == assetId } }
        }
    }

    func getNativeBalance() -> AssetBalance? {
        getBalance(forAssetId: ZanoAssetId)
    }

    // MARK: - Amount Parsing

    // Amounts of confidential assets are daemon-supplied 64-bit values that anyone can choose, so
    // these functions must not trap for any input: they run on every sync.

    static func clampedAmount(_ value: Any?) -> Int64 {
        guard let number = value as? NSNumber, number.compare(0) == .orderedDescending else { return 0 }
        return Int64(clamping: number.uint64Value)
    }

    static func legacyAmount(_ value: Any?, fee: UInt64, isIncome: Bool) -> Int64 {
        let amount = Int64(clamping: ((value as? NSNumber)?.int64Value ?? 0).magnitude)
        return isIncome ? amount : amount - Int64(clamping: fee)
    }

    /// Builds the record of a transfer whose funds all came back to this wallet, or nil when the
    /// entries do not show that. An asset whose total does not fit into UInt64 is skipped.
    static func selfSendTransaction(txHash: String, employedEntries: [String: Any], fee: UInt64, height: UInt64, timestamp: Int, comment: String?, sentTransfer: SendResult?, walletAddress: String) -> Transaction? {
        func amountsByAsset(_ key: String) -> [String: [UInt64]] {
            let entries = employedEntries[key] as? [[String: Any]] ?? []
            return entries.reduce(into: [:]) { result, entry in
                let assetId = entry["asset_id"] as? String ?? ZanoAssetId
                let amount = (entry["amount"] as? NSNumber)?.uint64Value ?? 0
                result[assetId, default: []].append(amount)
            }
        }

        let spentByAsset = amountsByAsset("spent")
        var transactions: [Transaction] = []

        for (assetId, received) in amountsByAsset("receive").sorted(by: { $0.key < $1.key }) {
            guard let totalReceived = safeSum(received), totalReceived > 0,
                  let totalSpent = spentByAsset[assetId].flatMap({ safeSum($0) }),
                  let expectedSpent = assetId == ZanoAssetId ? safeSum([totalReceived, fee]) : totalReceived,
                  expectedSpent == totalSpent
            else { continue }

            let sentAmount: UInt64
            if let sentTransfer, sentTransfer.assetId == assetId {
                sentAmount = sentTransfer.amount
            } else {
                // Heuristic: the first individual output is the likely sent amount
                sentAmount = received.first ?? totalReceived
            }

            transactions.append(Transaction(
                hash: txHash,
                assetId: assetId,
                type: .sentToSelf,
                blockHeight: height,
                amount: Int64(clamping: sentAmount),
                fee: fee,
                isPending: height == 0,
                isFailed: false,
                timestamp: timestamp,
                note: comment,
                recipientAddress: walletAddress.isEmpty ? nil : walletAddress
            ))
        }

        return transactions.first { $0.assetId != ZanoAssetId } ?? transactions.first
    }

    // MARK: - Static Methods

    static func isValid(address: String, networkType: NetworkType) -> Bool {
        let api = ZanoWalletAPI(logger: nil)
        return api.isValidAddress(address, networkType: networkType)
    }

    static func address(wallet: ZanoWallet) throws -> String {
        switch wallet {
        case let .legacy(words, passphrase):
            guard let address = try ZanoWalletAPI.generateAddress(
                seed: words.joined(separator: " "),
                seedPassword: passphrase
            ) else {
                throw ZanoKitError.invalidSeed
            }
            return address

        case let .bip39(words, passphrase, _):
            let hex = try secretDerivationFromBip39(mnemonic: words, passphrase: passphrase)
            guard let address = try ZanoWalletAPI.generateAddress(
                secretDerivationHex: hex,
                isAuditable: false
            ) else {
                throw ZanoKitError.invalidSeed
            }
            return address
        }
    }

    // MARK: - Internal Types

    struct SendResult {
        let txHash: String
        let assetId: String
        let amount: UInt64
        let address: String
    }

    struct Asset: Equatable {
        let assetId: String
        let ticker: String
        let fullName: String
        let decimalPoint: Int
        let totalMaxSupply: UInt64
        let currentSupply: UInt64
        let metaInfo: String?
    }

    struct AssetBalance: Equatable {
        let assetId: String
        let total: Int64
        let unlocked: Int64
        let awaitingIn: Int64
        let awaitingOut: Int64

        static func == (lhs: AssetBalance, rhs: AssetBalance) -> Bool {
            lhs.assetId == rhs.assetId &&
                lhs.total == rhs.total &&
                lhs.unlocked == rhs.unlocked &&
                lhs.awaitingIn == rhs.awaitingIn &&
                lhs.awaitingOut == rhs.awaitingOut
        }
    }

    struct Transaction: Equatable {
        let hash: String
        let assetId: String
        let type: TransactionType
        let blockHeight: UInt64
        let amount: Int64
        let fee: UInt64
        let isPending: Bool
        let isFailed: Bool
        let timestamp: Int
        let note: String?
        let recipientAddress: String?

        /// Unique identifier for the transaction (hash + assetId)
        var uid: String {
            "\(hash)_\(assetId)"
        }

        static func == (lhs: Transaction, rhs: Transaction) -> Bool {
            lhs.hash == rhs.hash &&
                lhs.assetId == rhs.assetId &&
                lhs.type == rhs.type &&
                lhs.blockHeight == rhs.blockHeight &&
                lhs.amount == rhs.amount &&
                lhs.fee == rhs.fee &&
                lhs.isPending == rhs.isPending &&
                lhs.isFailed == rhs.isFailed &&
                lhs.timestamp == rhs.timestamp &&
                lhs.note == rhs.note &&
                lhs.recipientAddress == rhs.recipientAddress
        }
    }
}

protocol ZanoCoreDelegate: AnyObject {
    func assetsDidChange(assets: [ZanoCore.Asset])
    func balancesDidChange(balances: [ZanoCore.AssetBalance])
    func transactionsDidChange(transactions: [ZanoCore.Transaction])
    func walletStateDidChange(state: WalletState)
}
