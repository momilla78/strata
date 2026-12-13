import Foundation

/// Grandfather-father-son selection, with the same rules as `restic forget`: the newest
/// run of each of the last N days, ISO weeks and months is kept. The newest run overall is
/// always kept, whatever the numbers say.
public enum RetentionPolicy {
    public static func keep<T>(_ items: [T], date: (T) -> Date, retention: Retention,
                               calendar: Calendar = Calendar(identifier: .iso8601)) -> (keep: [T], drop: [T]) {
        let sorted = items.sorted { date($0) > date($1) }
        var kept = Set<Int>()
        func select(_ count: Int, bucket: (Date) -> DateComponents) {
            guard count > 0 else { return }
            var seen = Set<DateComponents>()
            for (index, item) in sorted.enumerated() {
                let key = bucket(date(item))
                if seen.contains(key) { continue }
                seen.insert(key)
                kept.insert(index)
                if seen.count == count { break }
            }
        }
        select(retention.daily) { calendar.dateComponents([.year, .month, .day], from: $0) }
        select(retention.weekly) { calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: $0) }
        select(retention.monthly) { calendar.dateComponents([.year, .month], from: $0) }
        if !sorted.isEmpty { kept.insert(0) }
        var keep: [T] = [], drop: [T] = []
        for (index, item) in sorted.enumerated() {
            if kept.contains(index) { keep.append(item) } else { drop.append(item) }
        }
        return (keep, drop)
    }

    /// The same policy as `restic forget` flags.
    public static func resticFlags(_ retention: Retention) -> [String] {
        var flags: [String] = []
        if retention.daily > 0 { flags += ["--keep-daily", String(retention.daily)] }
        if retention.weekly > 0 { flags += ["--keep-weekly", String(retention.weekly)] }
        if retention.monthly > 0 { flags += ["--keep-monthly", String(retention.monthly)] }
        return flags
    }
}
