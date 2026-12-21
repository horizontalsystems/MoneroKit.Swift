import Foundation
import GRDB

public class SubAddress: Record {
    public var address: String
    public var index: Int
    public var transactionsCount: Int
    public var accountIndex: Int

    init(address: String, index: Int, transactionsCount: Int = 0, accountIndex: Int = 0) {
        self.address = address
        self.index = index
        self.transactionsCount = transactionsCount
        self.accountIndex = accountIndex

        super.init()
    }

    override open class var databaseTableName: String {
        "SubAddresss"
    }

    enum Columns: String, ColumnExpression, CaseIterable {
        case address
        case index
        case transactionsCount
        case accountIndex
    }

    required init(row: Row) throws {
        address = try row.string(Columns.address)
        index = try row.int(Columns.index)
        transactionsCount = try row.int(Columns.transactionsCount)
        accountIndex = try row.int(Columns.accountIndex)

        try super.init(row: row)
    }

    override open func encode(to container: inout PersistenceContainer) throws {
        container[Columns.address] = address
        container[Columns.index] = index
        container[Columns.transactionsCount] = transactionsCount
        container[Columns.accountIndex] = accountIndex
    }
}
