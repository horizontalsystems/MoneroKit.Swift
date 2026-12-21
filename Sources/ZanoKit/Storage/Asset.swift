import Foundation
import GRDB

class Asset: Record {
    var assetId: String
    var ticker: String
    var fullName: String
    var decimalPoint: Int
    var totalMaxSupply: UInt64
    var currentSupply: UInt64
    var metaInfo: String?

    init(assetId: String, ticker: String, fullName: String, decimalPoint: Int, totalMaxSupply: UInt64, currentSupply: UInt64, metaInfo: String?) {
        self.assetId = assetId
        self.ticker = ticker
        self.fullName = fullName
        self.decimalPoint = decimalPoint
        self.totalMaxSupply = totalMaxSupply
        self.currentSupply = currentSupply
        self.metaInfo = metaInfo

        super.init()
    }

    override open class var databaseTableName: String {
        "assets"
    }

    enum Columns: String, ColumnExpression, CaseIterable {
        case assetId
        case ticker
        case fullName
        case decimalPoint
        case totalMaxSupply
        case currentSupply
        case metaInfo
    }

    required init(row: Row) throws {
        assetId = try row.string(Columns.assetId)
        ticker = try row.string(Columns.ticker)
        fullName = try row.string(Columns.fullName)
        decimalPoint = try row.int(Columns.decimalPoint)
        // Stored as TEXT to handle values > Int64.max
        totalMaxSupply = try UInt64(row.string(Columns.totalMaxSupply)) ?? 0
        currentSupply = try UInt64(row.string(Columns.currentSupply)) ?? 0
        metaInfo = try row.optionalString(Columns.metaInfo)

        try super.init(row: row)
    }

    override open func encode(to container: inout PersistenceContainer) throws {
        container[Columns.assetId] = assetId
        container[Columns.ticker] = ticker
        container[Columns.fullName] = fullName
        container[Columns.decimalPoint] = decimalPoint
        // Store as TEXT to handle values > Int64.max
        container[Columns.totalMaxSupply] = String(totalMaxSupply)
        container[Columns.currentSupply] = String(currentSupply)
        container[Columns.metaInfo] = metaInfo
    }
}
