import XCTest
@testable import ZanoKit

/// `testKnownDates` depends on the device calendar unless the formatter fixes it, so run these
/// tests with `-testLanguage th -testRegion TH` (Buddhist calendar) as well.
final class RestoreHeightTests: XCTestCase {
    private func date(_ string: String) -> Date {
        ISO8601DateFormatter().date(from: "\(string)T00:00:00Z")!
    }

    func testKnownDates() {
        XCTAssertEqual(RestoreHeight.getDate(height: 0), date("2019-05-09"))
        XCTAssertEqual(RestoreHeight.getDate(height: 864_507), date("2021-01-01"))
        XCTAssertEqual(RestoreHeight.getHeight(date: date("2021-01-01")), 864_507)
        XCTAssertEqual(RestoreHeight.getHeight(date: date("2019-04-01")), 0)
    }

    // The app turns the creation date into UInt64, which traps below 0.
    func testTimestampIsNeverNegative() {
        for height in stride(from: Int64(0), through: 3_300_000, by: 100_000) {
            XCTAssertGreaterThan(RestoreHeight.getDate(height: height).timeIntervalSince1970, 1_557_000_000)
        }
    }

    func testFormatterIgnoresDeviceSettings() {
        let formatter = RestoreHeight.makeDayFormatter()

        XCTAssertEqual(formatter.locale.identifier, "en_US_POSIX")
        XCTAssertEqual(formatter.calendar.identifier, .gregorian)
        XCTAssertEqual(formatter.timeZone.secondsFromGMT(), 0)
        XCTAssertEqual(formatter.date(from: "2021-01-01"), date("2021-01-01"))
    }
}
