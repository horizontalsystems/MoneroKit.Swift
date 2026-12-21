import Foundation
import GRDB

class WalletInfo: Record {
    var id: String = "single-row-id"
    // Stored as text to safely handle UInt64 values > Int64.max
    var creationTimestampText: String

    init(creationTimestamp: UInt64) {
        creationTimestampText = String(creationTimestamp)
        super.init()
    }

    override open class var databaseTableName: String {
        "wallet_info"
    }

    enum Columns: String, ColumnExpression, CaseIterable {
        case id
        case creationTimestampText
    }

    required init(row: Row) throws {
        id = try row.string(Columns.id)
        creationTimestampText = try row.string(Columns.creationTimestampText)
        try super.init(row: row)
    }

    override open func encode(to container: inout PersistenceContainer) throws {
        container[Columns.id] = id
        container[Columns.creationTimestampText] = creationTimestampText
    }

    func creationTimestamp() throws -> UInt64 {
        // A default here would look like a changed restore point and cause a rescan.
        guard let timestamp = UInt64(creationTimestampText) else {
            throw RowValueError(column: Columns.creationTimestampText.name)
        }
        return timestamp
    }
}
