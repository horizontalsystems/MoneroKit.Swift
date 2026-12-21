import Foundation
import GRDB

class BlockHeights: Record {
    var id: String = "single-row-id"
    var daemonHeight: Int
    var walletHeight: Int

    init(daemonHeight: Int, walletHeight: Int) {
        self.daemonHeight = daemonHeight
        self.walletHeight = walletHeight

        super.init()
    }

    override open class var databaseTableName: String {
        "BlockHeights"
    }

    enum Columns: String, ColumnExpression, CaseIterable {
        case id
        case daemonHeight
        case walletHeight
    }

    required init(row: Row) throws {
        id = try row.string(Columns.id)
        daemonHeight = try row.int(Columns.daemonHeight)
        walletHeight = try row.int(Columns.walletHeight)

        try super.init(row: row)
    }

    override open func encode(to container: inout PersistenceContainer) throws {
        container[Columns.daemonHeight] = daemonHeight
        container[Columns.walletHeight] = walletHeight
        container[Columns.id] = id
    }
}
