import Foundation

/// Formats durable millisecond timestamps into concise Chinese relative labels for the session list.
enum MobileRelativeTime {
    /// Earliest valid session timestamp (2000-01-01T00:00:00Z) so small placeholder numbers stay hidden.
    private static let minimumValidMs: Double = 946_684_800_000

    /// Produces a compact relative timestamp suitable for a single-line session row.
    /// - Parameters:
    ///   - updatedAtMs: Host timestamp in Unix milliseconds.
    ///   - now: reference time; defaults to the current clock.
    ///   - calendar: calendar used to distinguish yesterday and prior years.
    /// - Returns: a concise label such as `刚刚`, `5 分钟前`, `3 小时前`, `昨天`, `11月20日`, or `nil` for invalid input.
    static func label(updatedAtMs: Double, now: Date = Date(), calendar: Calendar = .current) -> String? {
        guard updatedAtMs.isFinite, updatedAtMs >= minimumValidMs else { return nil }
        let date = Date(timeIntervalSince1970: updatedAtMs / 1000)
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 { return "刚刚" }
        if elapsed < 3_600 {
            return "\(Int(elapsed / 60)) 分钟前"
        }
        if elapsed < 86_400, calendar.isDate(date, inSameDayAs: now) {
            return "\(Int(elapsed / 3_600)) 小时前"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "昨天"
        }
        let nowYear = calendar.component(.year, from: now)
        let dateYear = calendar.component(.year, from: date)
        let month = calendar.component(.month, from: date)
        let day = calendar.component(.day, from: date)
        if dateYear == nowYear {
            return "\(month)月\(day)日"
        }
        return "\(dateYear)/\(month)/\(day)"
    }
}
