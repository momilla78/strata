import Foundation

/// What changes between two configurations, for the person who approves them: the values, not
/// the text. Both files go through the same decoding the app uses, so the order of the keys,
/// the spaces and the defaults written or left out make no difference, and what is shown is
/// what will be in use. What gets approved is still the exact file.
enum ConfigChanges {
    /// One line for each value: `-` before, `+` after. Without `old`, every value is new.
    static func describe(from old: Data?, to new: Data) throws -> String {
        let after = try tree(new)
        // An approved copy that this version cannot read has nothing to compare with.
        let before = old.flatMap { try? tree($0) }
        var lines: [String] = []
        compare("", before, after, &lines)

        let known = before == nil ? [] : ignored(try object(old!), before!)
        let unknown = ignored(try object(new), after)
        lines += known.filter { !unknown.contains($0) }.map { "- \($0)   (a key this version ignores)" }
        lines += unknown.map { "\(known.contains($0) ? " " : "+") \($0)   (a key this version ignores)" }
        if hasRepeatedKeys(new) {
            lines.append("! A key is written twice in the same place: only one of its values counts, the one shown.")
        }
        if lines.isEmpty { return "Only the way the file is written changes: every value is the same." }
        return lines.joined(separator: "\n")
    }

    private static func object(_ data: Data) throws -> Any { try JSONSerialization.jsonObject(with: data) }

    private static func tree(_ data: Data) throws -> Any {
        try object(JSONEncoder.backup.encode(Configuration.decode(data)))
    }

    private static func compare(_ path: String, _ old: Any?, _ new: Any?, _ lines: inout [String]) {
        let sample = new ?? old
        if sample is [String: Any], old == nil || old is [String: Any] {
            let before = old as? [String: Any] ?? [:], after = new as? [String: Any] ?? [:]
            for key in Set(before.keys).union(after.keys).sorted() { compare(join(path, key), before[key], after[key], &lines) }
        } else if sample is [Any], old == nil || old is [Any] {
            compareLists(path, old as? [Any], new as? [Any], &lines)
        } else {
            let before = old.map(text), after = new.map(text)
            guard before != after else { return }
            if let before { lines.append("- \(path): \(before)") }
            if let after { lines.append("+ \(path): \(after)") }
        }
    }

    private static func compareLists(_ path: String, _ old: [Any]?, _ new: [Any]?, _ lines: inout [String]) {
        // Backups and destinations, by name.
        if let before = named(old ?? []), let after = named(new ?? []), !(before.isEmpty && after.isEmpty) {
            let names = before.map(\.name), newNames = after.map(\.name)
            for name in newNames + names.filter({ !newNames.contains($0) }) {
                compare("\(path)[\(visible(name))]", before.first { $0.name == name }?.value, after.first { $0.name == name }?.value, &lines)
            }
            compareOrder(path, names.filter(newNames.contains), newNames.filter(names.contains), &lines)
            return
        }
        let before = (old ?? []).map(text), after = (new ?? []).map(text)
        if (old == nil || new == nil) && before.isEmpty && after.isEmpty {
            lines.append("\(new == nil ? "-" : "+") \(path): []")
            return
        }
        var left = before, added: [String] = []
        for item in after { if let index = left.firstIndex(of: item) { left.remove(at: index) } else { added.append(item) } }
        lines += left.map { "- \(path): \($0)" } + added.map { "+ \(path): \($0)" }
        if left.isEmpty && added.isEmpty { compareOrder(path, before, after, &lines) }
    }

    private static func compareOrder(_ path: String, _ old: [String], _ new: [String], _ lines: inout [String]) {
        guard old != new else { return }
        lines.append("- \(path), order: \(old.map(visible).joined(separator: ", "))")
        lines.append("+ \(path), order: \(new.map(visible).joined(separator: ", "))")
    }

    /// Nil when the items have no name, or share one.
    private static func named(_ list: [Any]) -> [(name: String, value: Any)]? {
        let items = list.compactMap { item in ((item as? [String: Any])?["name"] as? String).map { (name: $0, value: item) } }
        return items.count == list.count && Set(items.map(\.name)).count == items.count ? items : nil
    }

    /// What the file says and the decoded configuration does not.
    private static func ignored(_ raw: Any, _ used: Any, _ path: String = "") -> [String] {
        if let raw = raw as? [String: Any], let used = used as? [String: Any] {
            return raw.keys.sorted().flatMap { key in
                used[key].map { ignored(raw[key]!, $0, join(path, key)) } ?? ["\(join(path, key)): \(text(raw[key]!))"]
            }
        }
        if let raw = raw as? [Any], let used = used as? [Any], raw.count == used.count {
            return zip(raw, used).enumerated().flatMap { index, pair in
                ignored(pair.0, pair.1, "\(path)[\(named(raw).map { visible($0[index].name) } ?? "\(index + 1)")]")
            }
        }
        return []
    }

    /// The decoder keeps one value for a key written twice and says nothing.
    private static func hasRepeatedKeys(_ data: Data) -> Bool {
        func count(_ value: Any) -> Int {
            if let value = value as? [String: Any] { return value.count + value.values.map(count).reduce(0, +) }
            return (value as? [Any])?.map(count).reduce(0, +) ?? 0
        }
        guard let parsed = try? object(data) else { return false }
        let text = String(decoding: data, as: UTF8.self)
        // Every string, so that a colon inside one is not taken for a key.
        let strings = text.matches(of: #/"(?:[^"\\]|\\.)*+"(\s*+:)?/#)
        return strings.filter { $0.output.1 != nil }.count != count(parsed)
    }

    private static func join(_ path: String, _ key: String) -> String { path.isEmpty ? visible(key) : "\(path).\(visible(key))" }

    private static func text(_ value: Any) -> String {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
        return visible(data.map { String(decoding: $0, as: UTF8.self) } ?? "?")
    }

    /// Characters that would hide or reorder what you are reading are written out.
    static func visible(_ text: String) -> String {
        text.unicodeScalars.reduce(into: "") { result, scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned:
                result += "\\u{\(String(scalar.value, radix: 16))}"
            case .spaceSeparator where scalar != " ":
                result += "\\u{\(String(scalar.value, radix: 16))}"
            default: result.unicodeScalars.append(scalar)
            }
        }
    }
}
