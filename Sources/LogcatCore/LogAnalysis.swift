import Foundation

public enum LogAnalysis {
    private static let tracePattern = try! NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9_])["']?trace_id["']?\s*[:=]\s*(?:"([^"\\]+)"|'([^'\\]+)'|([A-Za-z0-9._:/+-]+)(?=$|[\s,;&}\])]))"#)

    public static func trace(_ entry: LogEntry) -> String? {
        guard !entry.sourceWasTruncated, entry.message.localizedCaseInsensitiveContains("trace_id") else { return nil }
        let text = entry.message
        var value: String?
        for match in tracePattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = (1...3).compactMap({ Range(match.range(at: $0), in: text) }).first else { return nil }
            let id = String(text[range])
            guard !id.isEmpty, id.count <= 256, !["null", "nil", "-", "unknown", "<private>"].contains(id.lowercased()),
                  value == nil || id == value else { return nil }
            value = id
        }
        return value
    }

    public static func index(of id: UInt64, in rows: [LogEntry]) -> Int? {
        var low = 0, high = rows.count
        while low < high {
            let mid = (low + high) / 2
            if rows[mid].id <= id { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { return nil }
        let row = rows[low - 1]
        return row.id == id || row.sourceIDs.contains(id) ? low - 1 : nil
    }

    private static func seconds(_ value: String) -> Double? {
        let fields = value.prefix(while: { $0 != "+" && $0 != "-" }).split(separator: ":")
        guard fields.count == 3, let h = Int(fields[0]), let m = Int(fields[1]), let s = Double(fields[2]),
              (0..<24).contains(h), (0..<60).contains(m), s >= 0, s < 60 else { return nil }
        return Double(h * 3600 + m * 60) + s
    }
    public static func interval(_ a: LogEntry, _ b: LogEntry) -> String? {
        guard !a.date.isEmpty, a.date == b.date,
              a.time.drop(while: { !"+-".contains($0) }) == b.time.drop(while: { !"+-".contains($0) }),
              let from = seconds(a.time), let to = seconds(b.time), to >= from else { return nil }
        let duration = to - from
        if duration < 60 { return String(format: "%.0f ms", duration * 1000) }
        return String(format: "%.3f s", duration)
    }

    public struct ErrorGroup: Identifiable {
        public var id: UInt64 { first.id }
        public let title: String
        public let frame: String?
        public let first: LogEntry
        public var last: LogEntry
        public var count: Int
    }
    private struct Fingerprint: Hashable {
        let tag: String, message: String, frame: String?
    }
    /// Consecutive frames belong to one stack only if process, thread and tag agree.
    public static func groups(_ rows: [LogEntry]) -> [ErrorGroup] {
        var result: [Fingerprint: ErrorGroup] = [:]
        var index = 0
        while index < rows.count {
            if Task.isCancelled { return [] }
            let row = rows[index]
            index += 1
            guard row.level == .error || row.level == .fatal else { continue }
            var title = row.message.trimmingCharacters(in: .whitespaces)
            var frame: String?
            let crash = title.hasPrefix("FATAL EXCEPTION")
            var foundCause = false
            while index < rows.count {
                let next = rows[index]
                guard next.pid == row.pid, next.tid == row.tid, next.tag == row.tag,
                      next.level == .error || next.level == .fatal else { break }
                let line = next.message.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("at ") {
                    if frame == nil && !["at android.", "at java.", "at kotlin.", "at androidx.", "at com.android."].contains(where: line.hasPrefix) {
                        frame = line
                    }
                } else if crash && !foundCause && line.hasPrefix("Process:") {
                    // A process header by itself is not an incident.
                } else if line.hasPrefix("Caused by:") || (crash && !foundCause && (line.contains("Exception") || line.contains("Error"))) {
                    title = line.replacingOccurrences(of: "Caused by: ", with: "")
                    frame = nil; foundCause = true
                } else { break }
                index += 1
            }
            if frame != nil, let type = title.split(separator: ":").first, type.hasSuffix("Exception") || type.hasSuffix("Error") {
                title = String(type)
            }
            let key = Fingerprint(tag: row.tag, message: title, frame: frame)
            if result[key] == nil {
                result[key] = ErrorGroup(title: title, frame: frame, first: row, last: row, count: 1)
            } else {
                result[key]?.last = row
                result[key]?.count += 1
            }
        }
        return result.values.sorted { $0.count == $1.count ? $0.id < $1.id : $0.count > $1.count }
    }
}

public enum LogJSONComparison {
    public struct Difference: Identifiable {
        public var id: String { path }
        public let path: String
        public let before: String?
        public let after: String?
    }
    public static func compare(_ before: String, _ after: String, ignoreTime: Bool) -> [Difference]? {
        func flatten(_ text: String) -> [String: String]? {
            guard !text.contains("<…>"), let doc = LogJSONDocument.parse(text) else { return nil }
            var fields: [String: String] = [:]
            var budget = 8 * 1024 * 1024
            func visit(_ node: LogJSONNode, _ path: String) -> Bool {
                budget -= path.utf8.count
                guard budget >= 0, !Task.isCancelled else { return false }
                fields[path] = node.isContainer ? node.opening + node.closing : node.value
                var occurrences: [String: Int] = [:]
                for child in node.children {
                    guard let key = child.key else { return false }
                    if ignoreTime && [#""timestamp""#, #""time""#, #""ts""#].contains(key.lowercased()) { continue }
                    occurrences[key, default: 0] += 1
                    let n = occurrences[key]!
                    let part = node.kind == .array ? key : "[" + key + "]" + (n > 1 ? "#\(n)" : "")
                    if !visit(child, path + part) { return false }
                }
                return true
            }
            for (i, fragment) in doc.fragments.enumerated() {
                guard visit(fragment.root, "$\(i + 1)") else { return nil }
            }
            return fields
        }
        guard let a = flatten(before), let b = flatten(after) else { return nil }
        return Set(a.keys).union(b.keys).sorted().compactMap { path in
            a[path] == b[path] ? nil : Difference(path: path, before: a[path], after: b[path])
        }
    }
}
