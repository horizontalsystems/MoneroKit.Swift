@testable import MoneroKit
import XCTest

/// `testKnownDates` depends on the device calendar unless the formatter fixes it, so run these
/// tests with `-testLanguage th -testRegion TH` (Buddhist calendar) as well.
final class RestoreHeightTests: XCTestCase {
    private func date(_ string: String) -> Date {
        ISO8601DateFormatter().date(from: "\(string)T00:00:00Z")!
    }

    func testKnownDates() {
        XCTAssertEqual(RestoreHeight.getDate(height: 0), date("2014-04-18"))
        XCTAssertEqual(RestoreHeight.getDate(height: 3_577_876), date("2026-01-01"))
        XCTAssertEqual(RestoreHeight.getHeight(date: date("2026-01-03")), 3_577_876)
        XCTAssertEqual(RestoreHeight.getHeight(date: date("2014-03-01")), 0)
    }

    func testFormatterIgnoresDeviceSettings() {
        let formatter = RestoreHeight.makeDayFormatter()

        XCTAssertEqual(formatter.locale.identifier, "en_US_POSIX")
        XCTAssertEqual(formatter.calendar.identifier, .gregorian)
        XCTAssertEqual(formatter.timeZone.secondsFromGMT(), 0)
        XCTAssertEqual(formatter.date(from: "2021-01-01"), date("2021-01-01"))
    }
}
