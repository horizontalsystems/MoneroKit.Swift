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
    var assetId: String
    var type: TransactionType
    var blockHeight: UInt64
    var amount: Int64
    var fee: UInt64
    var isPending: Bool
    var isFailed: Bool
    var timestamp: Int
    var note: String?
    var recipientAddress: String?

    init(hash: String, assetId: String, type: TransactionType, blockHeight: UInt64, amount: Int64, fee: UInt64, isPending: Bool, isFailed: Bool, timestamp: Int, note: String?, recipientAddress: String?) {
        // UID is derived from hash + assetId for consistency
        uid = "\(hash)_\(assetId)"
        self.hash = hash
        self.assetId = assetId
        self.type = type
        self.blockHeight = blockHeight.clampedForStorage
        self.amount = amount
        self.fee = fee.clampedForStorage
        self.isPending = isPending
        self.isFailed = isFailed
        self.timestamp = timestamp
        self.note = note
        self.recipientAddress = recipientAddress

        super.init()
    }

    override open class var databaseTableName: String {
        "transactions"
    }

    enum Columns: String, ColumnExpression, CaseIterable {
        case uid
        case hash
        case assetId
        case type
        case blockHeight
        case amount
        case fee
        case isPending
        case isFailed
        case timestamp
        case note
        case recipientAddress
    }

    required init(row: Row) throws {
        uid = try row.string(Columns.uid)
        hash = try row.string(Columns.hash)
        guard let type = try TransactionType(rawValue: row.int(Columns.type)) else {
            throw RowValueError(column: Columns.type.name)
        }
        self.type = type
        assetId = try row.string(Columns.assetId)
        blockHeight = try row.uint64(Columns.blockHeight)
        amount = try row.int64(Columns.amount)
        fee = try row.uint64(Columns.fee)
        isPending = try row.bool(Columns.isPending)
        isFailed = try row.bool(Columns.isFailed)
        timestamp = try row.int(Columns.timestamp)
        note = try row.optionalString(Columns.note)
        recipientAddress = try row.optionalString(Columns.recipientAddress)

        try super.init(row: row)
    }

    override open func encode(to container: inout PersistenceContainer) throws {
        container[Columns.uid] = uid
        container[Columns.hash] = hash
        container[Columns.assetId] = assetId
        container[Columns.type] = type
        container[Columns.blockHeight] = blockHeight
        container[Columns.amount] = amount
        container[Columns.fee] = fee
        container[Columns.isPending] = isPending
        container[Columns.isFailed] = isFailed
        container[Columns.timestamp] = timestamp
        container[Columns.note] = note
        container[Columns.recipientAddress] = recipientAddress
    }
}
