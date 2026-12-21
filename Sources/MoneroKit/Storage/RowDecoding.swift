import Foundation
import GRDB

/// A stored value that cannot be read as the expected type.
struct RowValueError: Error {
    let column: String
}

/// Throwing column readers. GRDB's `row[column]` subscripts use `try!` internally, so a corrupt
/// row would terminate the app. Some integer columns have TEXT affinity, so numbers stored as
/// text are accepted.
extension Row {
    private func storage(_ column: some ColumnExpression) -> DatabaseValue.Storage {
        let value: (any DatabaseValueConvertible)? = self[column]
        return value?.databaseValue.storage ?? .null
    }

    func int64(_ column: some ColumnExpression) throws -> Int64 {
        switch storage(column) {
        case let .int64(value):
            return value
        case let .double(value):
            if let value = Int64(exactly: value.rounded(.towardZero)) { return value }
        case let .string(value):
            if let value = Int64(value) { return value }
        default:
            break
        }

        throw RowValueError(column: column.name)
    }

    func int(_ column: some ColumnExpression) throws -> Int {
        guard let value = try Int(exactly: int64(column)) else {
            throw RowValueError(column: column.name)
        }
        return value
    }

    func uint64(_ column: some ColumnExpression) throws -> UInt64 {
        guard let value = try UInt64(exactly: int64(column)) else {
            throw RowValueError(column: column.name)
        }
        return value
    }

    func bool(_ column: some ColumnExpression) throws -> Bool {
        try int64(column) != 0
    }

    func string(_ column: some ColumnExpression) throws -> String {
        guard let value = try optionalString(column) else {
            throw RowValueError(column: column.name)
        }
        return value
    }

    func optionalString(_ column: some ColumnExpression) throws -> String? {
        switch storage(column) {
        case .null: return nil
        case let .string(value): return value
        case let .int64(value): return String(value)
        case let .double(value): return String(value)
        case .blob: throw RowValueError(column: column.name)
        }
    }
}

extension UInt64 {
    /// SQLite integers are signed 64-bit, and GRDB traps on larger values.
    var clampedForStorage: UInt64 {
        Swift.min(self, UInt64(Int64.max))
    }
}
