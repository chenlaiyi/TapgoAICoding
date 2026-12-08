import Foundation
import XCTest

final class MobileRelativeTimeTests: XCTestCase {
    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3_600)!
        return cal
    }

    private func date(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    func testFormatsRecentMinutesHoursYesterdayAndDates() {
        let now = date(year: 2026, month: 11, day: 29, hour: 15, minute: 30)
        let cal = calendar

        XCTAssertEqual(MobileRelativeTime.label(updatedAtMs: (now.timeIntervalSince1970 - 20) * 1000,
                                                now: now, calendar: cal), "刚刚")
        XCTAssertEqual(MobileRelativeTime.label(updatedAtMs: (now.timeIntervalSince1970 - 5 * 60) * 1000,
                                                now: now, calendar: cal), "5 分钟前")
        XCTAssertEqual(MobileRelativeTime.label(updatedAtMs: (now.timeIntervalSince1970 - 3 * 3600) * 1000,
                                                now: now, calendar: cal), "3 小时前")

        let yesterday = date(year: 2026, month: 11, day: 28, hour: 21, minute: 0)
        XCTAssertEqual(MobileRelativeTime.label(updatedAtMs: yesterday.timeIntervalSince1970 * 1000,
                                                now: now, calendar: cal), "昨天")

        let earlierThisYear = date(year: 2026, month: 10, day: 4, hour: 10, minute: 0)
        XCTAssertEqual(MobileRelativeTime.label(updatedAtMs: earlierThisYear.timeIntervalSince1970 * 1000,
                                                now: now, calendar: cal), "10月4日")

        let lastYear = date(year: 2025, month: 8, day: 12, hour: 9, minute: 0)
        XCTAssertEqual(MobileRelativeTime.label(updatedAtMs: lastYear.timeIntervalSince1970 * 1000,
                                                now: now, calendar: cal), "2025/8/12")
    }

    func testRejectsZeroNegativeAndNonFiniteTimestamps() {
        let now = date(year: 2026, month: 11, day: 29, hour: 15, minute: 30)
        XCTAssertNil(MobileRelativeTime.label(updatedAtMs: 0, now: now, calendar: calendar))
        XCTAssertNil(MobileRelativeTime.label(updatedAtMs: 1, now: now, calendar: calendar))
        XCTAssertNil(MobileRelativeTime.label(updatedAtMs: -100, now: now, calendar: calendar))
        XCTAssertNil(MobileRelativeTime.label(updatedAtMs: .nan, now: now, calendar: calendar))
    }
}
