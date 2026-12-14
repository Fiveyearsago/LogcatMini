import Foundation

public enum LogRedaction {
    // Match headers before key/value pairs, since cookies and bearer credentials may contain spaces.
    private static let headers = try! NSRegularExpression(pattern: #"(?im)\b(authorization|proxy-authorization|set-cookie|cookie)\s*[:=]\s*[^\r\n]*"#)
    private static let pairs = try! NSRegularExpression(pattern: #"(?i)(?<![\w-])(["']?(?:access[_-]?token|refresh[_-]?token|id[_-]?token|token|auth(?:orization)?|cookie|set-cookie|password|passwd|secret|api[_-]?key|gaid|idfa|adid|advertising[_-]?id|android[_-]?id|imei|udid|serial(?:number)?|device(?:[_-]?id)?|s)["']?\s*[:=]\s*)("(?:[^"\\]|\\.)*"|'[^']*'|[^\s,;&}\]]+)"#)
    private static let encoded = try! NSRegularExpression(pattern: #"(?i)(?:%22|\\")?(?:token|password|cookie|authorization|gaid|idfa|device_id|access_token|refresh_token|secret|api_key|s)(?:%22|\\")?(?:%3a|%3d|\s*:\s*(?:\\"|%22))"#)
    public static func mask(_ text: String) -> String {
        func replacing(_ regex: NSRegularExpression, in value: String, with template: String) -> String {
            regex.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: template)
        }
        let range = NSRange(text.startIndex..., in: text)
        if encoded.firstMatch(in: text, range: range) != nil { return "[已隐藏含编码敏感字段的记录]" }
        let stripped = replacing(headers, in: text, with: "$1: ***")
        var result = stripped
        let matches = pairs.matches(in: stripped, range: NSRange(stripped.startIndex..., in: stripped))
        for match in matches.reversed() {
            guard let range = Range(match.range(at: 2), in: result) else { continue }
            let token = result[range]
            if token.hasPrefix("{") || token.hasPrefix("[") || (token.first == "\"" && token.last != "\"") {
                return "[已隐藏含复杂敏感字段的记录]"
            }
            result.replaceSubrange(range, with: token.first == "\"" ? #""***""# : "***")
        }
        return result
    }
}

public struct LogExport {
    public let entries: [LogEntry]
    public let header: String
    public let redacted: Bool
    public init(entries: [LogEntry], device: String, package: String, redacted: Bool = false) {
        self.entries = entries
        self.redacted = redacted
        let clean = package.components(separatedBy: .newlines).joined(separator: " ")
        let label = redacted ? LogRedaction.mask(clean) : clean
        header = "# Logcat Mini | device=\(redacted ? "***" : device) | package=\(label.isEmpty ? "all" : label)"
    }
    public func render(_ row: LogEntry) -> String {
        redacted ? LogRedaction.mask(row.fullText) : row.fullText
    }
    public func write(to url: URL, progress: (Int) -> Void = { _ in }) throws {
        let fm = FileManager.default
        let temp = url.deletingLastPathComponent().appendingPathComponent(".logcat-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        defer { try? fm.removeItem(at: temp) }
        let file = try FileHandle(forWritingTo: temp)
        defer { try? file.close() }
        var chunk = Data((header + "\n").utf8)
        var lastUpdate = Date()
        for (i, row) in entries.enumerated() {
            try Task.checkCancellation()
            chunk.append(contentsOf: render(row).utf8); chunk.append(10)
            if chunk.count >= 256 * 1024 {
                try file.write(contentsOf: chunk); chunk.removeAll(keepingCapacity: true)
                if Date().timeIntervalSince(lastUpdate) > 0.1 { progress(i + 1); lastUpdate = Date() }
            }
        }
        try file.write(contentsOf: chunk)
        try file.close()
        try Task.checkCancellation()
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: temp)
        } else { try fm.moveItem(at: temp, to: url) }
        progress(entries.count)
    }
}

public enum SavedLogFile {
    // Normalized iOS simulator logs can have an em dash instead of a PID or thread number.
    private static let normalized = try! NSRegularExpression(pattern: #"^(\d{4}-\d\d-\d\d|[A-Za-z]{3}\s+\d{1,2})\s+(\d\d:\d\d:\d\d\S*)\s+(\d+|—) (\d+|—) ([VDIWEF]) (.+?): (.*)$"#)
    public static func read(_ url: URL, rules: [LogMergeRule] = []) throws -> LogBuffer {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, (info.fileSize ?? 0) <= 256 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        var buffer = LogBuffer(mergeRules: rules)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var partial = Data()
        var id: UInt64 = 0
        var previous: LogEntry?
        func append(_ bytes: Data) throws {
            try Task.checkCancellation()
            guard var line = String(data: bytes, encoding: .utf8), !line.utf8.contains(0) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            if line.last == "\r" { line.removeLast() }
            if id == 0 && line.hasPrefix("# Logcat Mini |") { return }
            id += 1
            guard id <= 1_000_000 else { throw CocoaError(.fileReadTooLarge) }
            var entry = LogParser.parse(line, id: id) ?? IOSLogParser.device(line, id: id)
            if entry == nil, let match = normalized.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) {
                func field(_ i: Int) -> String { Range(match.range(at: i), in: line).map { String(line[$0]) } ?? "" }
                entry = LogEntry(id: id, date: field(1), time: field(2), pid: field(3), tid: field(4),
                                 level: LogLevel(rawValue: field(5)) ?? .verbose, tag: field(6), message: field(7), raw: line)
            }
            let row = entry ?? LogEntry(id: id, date: previous?.date ?? "", time: previous?.time ?? "", pid: previous?.pid ?? "",
                                         tid: previous?.tid ?? "", level: previous?.level ?? .verbose, tag: previous?.tag ?? "文本",
                                         message: line, raw: line)
            previous = row
            buffer.append([row])
        }
        while let data = try file.read(upToCount: 128 * 1024), !data.isEmpty {
            var start = data.startIndex
            for end in data.indices where data[end] == 10 {
                partial.append(data[start..<end])
                try append(partial)
                partial.removeAll(keepingCapacity: true)
                start = end + 1
            }
            partial.append(data[start...])
            guard partial.count <= 8 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        }
        if !partial.isEmpty { try append(partial) }
        return buffer
    }
}
