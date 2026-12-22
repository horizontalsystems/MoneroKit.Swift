import Foundation

/// Decides how an outgoing history entry of wallet2 is reported: as a payment or as a transfer to
/// the same account, and with which amount.
///
/// wallet2 books every output that returns to the spending account as change. A transfer within
/// one account therefore has amount 0 once it is mined, and no incoming entry of its own. While it
/// is pending on the device that sent it, the amount is still the sent one.
enum OutgoingTransaction {
    struct Resolved: Equatable {
        let type: TransactionType
        /// 0 with `.sentToSelf` when the sent amount cannot be known.
        let amount: Int64
        let recipientAddress: String?
    }

    /// - Parameters:
    ///   - amount: the amount wallet2 reports for the entry.
    ///   - isPending: whether the entry is not mined yet.
    ///   - transfers: the destinations, without the change. Empty unless this wallet sent the transaction.
    ///   - ownOutputs: the outputs the transaction created in its own account, the change included.
    ///     Used only when there are no transfers.
    ///   - isOwnAddress: whether an address belongs to the account the entry spends from.
    ///   - ownAddress: the address of that account at a subaddress index, if known.
    static func resolve(
        amount: Int64,
        isPending: Bool,
        transfers: [MoneroCore.Transaction.Transfer],
        ownOutputs: [MoneroCore.Transaction.Output],
        isOwnAddress: (String) -> Bool,
        ownAddress: (Int) -> String?
    ) -> Resolved {
        // wallet2 refuses a destination with amount 0, so an outgoing entry has amount 0 only when
        // everything except the fee came back to the account. A pending entry of the sending
        // wallet still has the real amount and is recognised by its destinations. A transaction
        // that also pays someone else has a foreign destination and a non-zero amount.
        let isSelfSend = amount == 0 || (isPending && !transfers.isEmpty && transfers.allSatisfy { isOwnAddress($0.address) })

        guard isSelfSend else {
            return Resolved(type: .outgoing, amount: amount, recipientAddress: nil)
        }

        if !transfers.isEmpty {
            return Resolved(type: .sentToSelf, amount: sum(transfers.map(\.amount)), recipientAddress: transfers[0].address)
        }

        // The address of the lowest subaddress that was paid, like the first destination above.
        guard let sent = sentOutputs(ownOutputs), let index = sent.map(\.subaddressIndex).min() else {
            return Resolved(type: .sentToSelf, amount: 0, recipientAddress: nil)
        }

        return Resolved(type: .sentToSelf, amount: sum(sent.map(\.amount)), recipientAddress: ownAddress(Int(index)))
    }

    /// The outputs of a self-send that are the sent amount and not the change, or nil when they
    /// cannot be told apart. wallet2 sends the change to subaddress 0 of the spending account, and
    /// creates no change output when the change is 0, so:
    /// - outputs on other subaddresses are what was sent;
    /// - a single output on subaddress 0 is a transfer to the primary address with no change;
    /// - several outputs on subaddress 0 mean something was sent there besides the change, and
    ///   they cannot be told apart, so nothing is guessed, even with other subaddresses.
    static func sentOutputs(_ outputs: [MoneroCore.Transaction.Output]) -> [MoneroCore.Transaction.Output]? {
        let paid = outputs.filter { $0.amount > 0 }
        guard paid.filter({ $0.subaddressIndex == 0 }).count <= 1 else {
            return nil
        }

        let toSubaddresses = paid.filter { $0.subaddressIndex != 0 }
        if !toSubaddresses.isEmpty {
            return toSubaddresses
        }

        return paid.count == 1 ? paid : nil
    }

    private static func sum(_ amounts: [UInt64]) -> Int64 {
        var total: UInt64 = 0
        for amount in amounts {
            let (value, overflow) = total.addingReportingOverflow(amount)
            total = overflow ? .max : value
        }
        return Int64(clamping: total)
    }
}

/// Attaches to self-sends that have no destinations the outputs their amount is worked out from.
enum SelfSendOutputs {
    /// An output of the wallet, as far as it is needed here.
    struct Coin: Equatable {
        let txHash: String
        let accountIndex: UInt32
        let output: MoneroCore.Transaction.Output
    }

    /// A mined transfer within one account is reported by wallet2 with amount 0, and a wallet
    /// restored from seed has no destinations to take the amount from.
    static func needsOutputs(_ transaction: MoneroCore.Transaction) -> Bool {
        transaction.direction == .out && !transaction.isPending && !transaction.isFailed && transaction.amount == 0 && transaction.transfers.isEmpty
    }

    /// The block height is part of the key, so a transaction mined again at another height is read again.
    static func key(_ transaction: MoneroCore.Transaction) -> String {
        "\(transaction.hash):\(transaction.subaddrAccount):\(transaction.blockHeight)"
    }

    /// Sets `ownOutputs` of every entry that needs them: the outputs the transaction created in
    /// its own account. `read` returns the wallet's outputs of the given transactions; it is slow
    /// on a wallet with many outputs, so it is called only when an entry is not in `cache`.
    ///
    /// An entry is cached only once it cannot change any more: with outputs, and after
    /// `Kit.confirmationsThreshold` confirmations. Until then a reorg can remove or replace the
    /// outputs, and a read that raced one would otherwise stay for the whole session.
    ///
    /// Returns the error of a failed read. Nothing is cached then, and the entries that are not
    /// in the cache stay without outputs, that is without amount, until the next call.
    @discardableResult
    static func attach(
        to transactions: inout [MoneroCore.Transaction],
        cache: inout [String: [MoneroCore.Transaction.Output]],
        read: (Set<String>) throws -> [Coin]
    ) -> Error? {
        let indices = transactions.indices.filter { needsOutputs(transactions[$0]) }
        var readError: Error?

        for index in indices {
            transactions[index].ownOutputs = cache[key(transactions[index])] ?? []
        }

        let missing = indices.filter { cache[key(transactions[$0])] == nil }
        guard !missing.isEmpty else { return nil }

        do {
            var outputs: [String: [MoneroCore.Transaction.Output]] = [:] // "hash:account" -> outputs
            for coin in try read(Set(missing.map { transactions[$0].hash })) {
                outputs["\(coin.txHash):\(coin.accountIndex)", default: []].append(coin.output)
            }

            for index in missing {
                let transaction = transactions[index]
                let ownOutputs = outputs["\(transaction.hash):\(transaction.subaddrAccount)"] ?? []

                transactions[index].ownOutputs = ownOutputs
                if !ownOutputs.isEmpty, transaction.confirmations >= Kit.confirmationsThreshold {
                    cache[key(transaction)] = ownOutputs
                }
            }
        } catch {
            readError = error
        }

        return readError
    }
}

/// Maps the wallet's history entries to the stored records.
enum TransactionRecords {
    /// - Parameters:
    ///   - addresses: the known addresses of an account.
    ///   - stored: the records stored before. A transfer to self whose amount is not known now
    ///     keeps the amount and the recipient it was stored with: the destinations are lost when
    ///     the transaction is mined again after a reorg, and reading the outputs can fail.
    static func make(from transactions: [MoneroCore.Transaction], addresses: (Int) -> [SubAddress], stored: [Transaction]) -> [Transaction] {
        // Address by subaddress index, per account; built only for the accounts that need it.
        var addressesByAccount: [Int: [Int: String]] = [:]
        func accountAddresses(_ accountIndex: Int) -> [Int: String] {
            if let known = addressesByAccount[accountIndex] {
                return known
            }
            let known = Dictionary(addresses(accountIndex).map { ($0.index, $0.address) }, uniquingKeysWith: { first, _ in first })
            addressesByAccount[accountIndex] = known
            return known
        }

        var knownSelfSends: [String: Transaction] = [:]
        for record in stored where record.type == .sentToSelf && record.amount > 0 {
            knownSelfSends["\(record.hash):\(record.accountIndex)"] = record
        }

        return transactions.map { transaction in
            let accountIndex = Int(transaction.subaddrAccount)
            var type = TransactionType.incoming
            var amount = transaction.amount
            var recipientAddress: String? = nil

            switch transaction.direction {
            case .in:
                if let subAddressIndex = transaction.subaddrIndices.first {
                    recipientAddress = accountAddresses(accountIndex)[subAddressIndex]
                }
            case .out:
                let resolved = OutgoingTransaction.resolve(
                    amount: transaction.amount,
                    isPending: transaction.isPending,
                    transfers: transaction.transfers,
                    ownOutputs: transaction.ownOutputs,
                    isOwnAddress: { accountAddresses(accountIndex).values.contains($0) },
                    ownAddress: { accountAddresses(accountIndex)[$0] }
                )
                type = resolved.type
                amount = resolved.amount
                recipientAddress = resolved.recipientAddress

                if type == .sentToSelf, amount == 0, let known = knownSelfSends["\(transaction.hash):\(accountIndex)"] {
                    amount = known.amount
                    recipientAddress = known.recipientAddress
                }
            }

            return Transaction(
                hash: transaction.hash,
                type: type,
                blockHeight: transaction.blockHeight,
                amount: amount,
                fee: transaction.fee,
                isPending: transaction.isPending,
                isFailed: transaction.isFailed,
                timestamp: transaction.timestamp,
                note: transaction.note,
                recipientAddress: recipientAddress,
                accountIndex: accountIndex
            )
        }
    }
}
