import Foundation
import GRDB

// enum TransactionStatus: Int, DatabaseValueConvertible, Codable { case new, relayed, invalid }

public enum TransactionType: Int, DatabaseValueConvertible, Codable {
    case incoming = 1
    case outgoing = 2
    case sentToSelf = 3
}

class Transaction: Record {
    var uid: String
    var hash: String
    var type: TransactionType
    var blockHeight: UInt64
    var amount: Int64
    var fee: UInt64
    var isPending: Bool
    var isFailed: Bool
    var timestamp: Int
    var note: String?
    var recipientAddress: String?
    var accountIndex: Int

    init(hash: String, type: TransactionType, blockHeight: UInt64, amount: Int64, fee: UInt64, isPending: Bool, isFailed: Bool, timestamp: Int, note: String?, recipientAddress: String?, accountIndex: Int = 0) {
        uid = UUID().uuidString
        self.hash = hash
        self.type = type
        self.blockHeight = blockHeight.clampedForStorage
        self.amount = amount
        self.fee = fee.clampedForStorage
        self.isPending = isPending
        self.isFailed = isFailed
        self.timestamp = timestamp
        self.note = note
        self.recipientAddress = recipientAddress
        self.accountIndex = accountIndex

        super.init()
    }

    convenience init(timestamp: Int? = nil) {
        self.init(hash: "", type: .outgoing, blockHeight: 0, amount: 0, fee: 0, isPending: true, isFailed: false, timestamp: timestamp ?? Int(Date().timeIntervalSince1970), note: nil, recipientAddress: nil)
    }

    override open class var databaseTableName: String {
        "transactions"
    }

    enum Columns: String, ColumnExpression, CaseIterable {
        case uid
        case hash
        case type
        case blockHeight
        case amount
        case fee
        case isPending
        case isFailed
        case timestamp
        case note
        case recipientAddress
        case accountIndex
    }

    required init(row: Row) throws {
        uid = try row.string(Columns.uid)
        hash = try row.string(Columns.hash)
        guard let type = try TransactionType(rawValue: row.int(Columns.type)) else {
            throw RowValueError(column: Columns.type.name)
        }
        self.type = type
        blockHeight = try row.uint64(Columns.blockHeight)
        amount = try row.int64(Columns.amount)
        fee = try row.uint64(Columns.fee)
        isPending = try row.bool(Columns.isPending)
        isFailed = try row.bool(Columns.isFailed)
        timestamp = try row.int(Columns.timestamp)
        note = try row.optionalString(Columns.note)
        recipientAddress = try row.optionalString(Columns.recipientAddress)
        accountIndex = try row.int(Columns.accountIndex)

        try super.init(row: row)
    }

    override open func encode(to container: inout PersistenceContainer) throws {
        container[Columns.uid] = uid
        container[Columns.hash] = hash
        container[Columns.type] = type
        container[Columns.blockHeight] = blockHeight
        container[Columns.amount] = amount
        container[Columns.fee] = fee
        container[Columns.isPending] = isPending
        container[Columns.isFailed] = isFailed
        container[Columns.timestamp] = timestamp
        container[Columns.note] = note
        container[Columns.recipientAddress] = recipientAddress
        container[Columns.accountIndex] = accountIndex
    }
}
