import Foundation

/// In-memory copy of the wallet data the public getters report. It is loaded from storage once,
/// in `Kit.init`, and updated before every storage write, so a storage failure at runtime can
/// never show up as a zero balance, a missing account or an empty address.
final class WalletSnapshot {
    private struct Address {
        let address: String
        var transactionsCount: Int
    }

    private let lock = NSLock()
    private var _balance: (account: UInt32, info: BalanceInfo)?
    private var _accounts: [AccountInfo]
    private var _walletHeight: UInt64?
    private var addresses: [Int: [Int: Address]] = [:] // account index -> address index -> address

    init(balance: BalanceInfo?, balanceAccount: UInt32, accounts: [AccountInfo], walletHeight: UInt64?, addresses: [SubAddress]) {
        _balance = balance.map { (balanceAccount, $0) }
        _accounts = accounts
        _walletHeight = walletHeight

        for address in addresses where !address.address.isEmpty {
            self.addresses[address.accountIndex, default: [:]][address.index] = Address(address: address.address, transactionsCount: address.transactionsCount)
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: - Balance

    /// nil until the wallet has reported a balance for the account: the balance of another account
    /// is never returned.
    func balance(account: UInt32) -> BalanceInfo? {
        locked { _balance?.account == account ? _balance?.info : nil }
    }

    func update(balance: BalanceInfo, account: UInt32) {
        locked { _balance = (account, balance) }
    }

    /// Sets a known balance of the account only if the wallet has not reported one for it yet,
    /// in one step: a report that came first is never overwritten, and a later report replaces
    /// the seed.
    func seed(balance: BalanceInfo, account: UInt32) {
        locked {
            if _balance?.account != account {
                _balance = (account, balance)
            }
        }
    }

    // MARK: - Accounts

    var accounts: [AccountInfo] {
        locked { _accounts }
    }

    func account(index: UInt32) -> AccountInfo? {
        locked { _accounts.first { $0.index == index } }
    }

    func update(accounts: [AccountInfo]) {
        locked { _accounts = accounts }
    }

    func addIfMissing(account: AccountInfo) {
        locked {
            guard !_accounts.contains(where: { $0.index == account.index }) else { return }
            _accounts.append(account)
            _accounts.sort { $0.index < $1.index }
        }
    }

    func update(label: String?, accountIndex: UInt32) {
        locked {
            guard let position = _accounts.firstIndex(where: { $0.index == accountIndex }) else { return }
            _accounts[position] = AccountInfo(index: accountIndex, label: label, balance: _accounts[position].balance)
        }
    }

    // MARK: - Block heights

    var walletHeight: UInt64? {
        locked { _walletHeight }
    }

    func update(walletHeight: UInt64) {
        locked { _walletHeight = walletHeight }
    }

    // MARK: - Addresses

    func addresses(accountIndex: Int) -> [SubAddress] {
        locked { _addresses(accountIndex: accountIndex) }
    }

    func address(index: Int, accountIndex: Int) -> String? {
        locked { addresses[accountIndex]?[index]?.address }
    }

    /// The unused address with the highest index. When every known address is used (the next one
    /// could not be generated yet), the last address: it still belongs to the wallet, unlike "".
    func receiveAddress(accountIndex: Int) -> String? {
        locked {
            let addresses = _addresses(accountIndex: accountIndex)
            return (addresses.last { $0.transactionsCount == 0 } ?? addresses.last)?.address
        }
    }

    /// Adds or replaces the given addresses and returns all addresses of the account. Addresses
    /// are derived from the keys, so already known ones never become invalid, and their
    /// transaction counts are kept.
    @discardableResult
    func merge(addresses newAddresses: [(index: Int, address: String)], accountIndex: Int) -> [SubAddress] {
        locked {
            for (index, address) in newAddresses {
                let count = addresses[accountIndex]?[index]?.transactionsCount ?? 0
                addresses[accountIndex, default: [:]][index] = Address(address: address, transactionsCount: count)
            }
            return _addresses(accountIndex: accountIndex)
        }
    }

    /// Replaces all transaction counts; addresses missing from `counts` get 0.
    func update(addressTransactionCounts counts: [Int: [Int: Int]]) {
        locked {
            for accountIndex in Array(addresses.keys) {
                for index in Array(addresses[accountIndex, default: [:]].keys) {
                    addresses[accountIndex]?[index]?.transactionsCount = counts[accountIndex]?[index] ?? 0
                }
            }
        }
    }

    // MARK: - Reset

    /// Forgets everything derived from the native wallet file. The first two addresses of the
    /// account are kept: they are created together with the kit and stay valid.
    func reset(keepingInitialAddressesOf accountIndex: Int) -> [SubAddress] {
        locked {
            let initial = (addresses[accountIndex] ?? [:]).filter { $0.key <= 1 }.mapValues { Address(address: $0.address, transactionsCount: 0) }

            _balance = nil
            _accounts = []
            _walletHeight = nil
            addresses = [accountIndex: initial]

            return _addresses(accountIndex: accountIndex)
        }
    }

    // `SubAddress` is a mutable GRDB record, so callers always get their own instances.
    private func _addresses(accountIndex: Int) -> [SubAddress] {
        (addresses[accountIndex] ?? [:])
            .sorted { $0.key < $1.key }
            .map { SubAddress(address: $0.value.address, index: $0.key, transactionsCount: $0.value.transactionsCount, accountIndex: accountIndex) }
    }
}
