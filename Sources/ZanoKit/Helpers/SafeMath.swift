import Foundation

/// Sync progress in percent (0...100) and the number of blocks left. Heights come from the node,
/// so no combination of values may trap.
func syncProgress(current: UInt64, target: UInt64, start: UInt64) -> (progress: Int, remaining: Int) {
    guard target > start else { return (progress: 100, remaining: 0) }

    let total = target - start
    let synced = current > start ? min(current - start, total) : 0

    // synced <= total, so the quotient is at most 100 and the division cannot overflow.
    let progress = total.dividingFullWidth(synced.multipliedFullWidth(by: 100)).quotient

    return (progress: Int(clamping: progress), remaining: Int(clamping: total - synced))
}

/// nil when the sum does not fit into UInt64.
func safeSum(_ values: [UInt64]) -> UInt64? {
    var sum: UInt64 = 0
    for value in values {
        let (partial, overflow) = sum.addingReportingOverflow(value)
        guard !overflow else { return nil }
        sum = partial
    }
    return sum
}
