import Foundation

/// The anti-emptying guard. A backup of mail or contacts normally never shrinks, so any
/// drop freezes retention until you confirm it from the app: a closed Google account
/// that empties Apple Mail must not, run after run, push the good backups out of retention.
public enum ShrinkGuard {
    public enum Verdict: Equatable, Sendable {
        case ok(counters: [String: Int])
        /// Retention must not run. `trip` is new if the drop happened in this run.
        case tripped(GuardTrip, isNew: Bool)
    }

    /// - Parameters:
    ///   - current: values counted for this run.
    ///   - state: the job's state before the run.
    public static func evaluate(current: [String: Int], state: JobState, now: Date = Date()) -> Verdict {
        for (counter, value) in current.sorted(by: { $0.key < $1.key }) {
            if let previous = state.counters[counter], value < previous {
                return .tripped(GuardTrip(counter: counter, previous: previous, current: value, at: now), isNew: true)
            }
        }
        if let trip = state.guardTrip { return .tripped(trip, isNew: false) }
        var accepted = state.counters
        for (counter, value) in current { accepted[counter] = value }
        return .ok(counters: accepted)
    }
}

public enum Counters {
    /// Apple Mail keeps one `.emlx` (or `.partial.emlx`) file per message.
    public static func mailMessages(under path: String) -> Int {
        count(under: path) { $0.hasSuffix(".emlx") }
    }

    public static func files(under path: String) -> Int {
        count(under: path) { _ in true }
    }

    private static func count(under path: String, matching: (String) -> Bool) -> Int {
        let root = URL(fileURLWithPath: expandTilde(path))
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey], options: []) else { return 0 }
        var total = 0
        while let url = enumerator.nextObject() as? URL {
            guard matching(url.lastPathComponent),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            total += 1
        }
        return total
    }
}
