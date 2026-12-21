import Foundation

/// In-memory copy of the wallet data the public getters report. It is loaded from storage once,
/// in `Kit.init`, and updated before every storage write, so a storage failure at runtime can
/// never show up as a zero balance or a missing asset.
final class WalletSnapshot {
    private let lock = NSLock()
    private var _assets: [AssetInfo]
    private var _balances: [BalanceInfo]
    private var _blockHeights: (wallet: UInt64, daemon: UInt64)?

    init(assets: [AssetInfo], balances: [BalanceInfo], blockHeights: (wallet: UInt64, daemon: UInt64)?) {
        _assets = assets
        _balances = balances
        _blockHeights = blockHeights
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var assets: [AssetInfo] {
        locked { _assets }
    }

    func update(assets: [AssetInfo]) {
        locked { _assets = assets }
    }

    var balances: [BalanceInfo] {
        locked { _balances }
    }

    func update(balances: [BalanceInfo]) {
        locked { _balances = balances }
    }

    var blockHeights: (wallet: UInt64, daemon: UInt64)? {
        locked { _blockHeights }
    }

    func update(blockHeights: (wallet: UInt64, daemon: UInt64)) {
        locked { _blockHeights = blockHeights }
    }

    /// Forgets everything derived from the native wallet file.
    func reset() {
        locked {
            _assets = []
            _balances = []
            _blockHeights = nil
        }
    }
}
