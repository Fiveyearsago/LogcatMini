import Foundation
import SQLite3

struct AnalysisGrid: Equatable {
    let columns: [String]
    let rows: [[String]]
    var partial = false
    static let rowLimit = 50_000
    static let cellLimit = 1_000_000
    static let byteLimit = 24 * 1_048_576

    init(columns: [String], rows: [[String]], partial: Bool = false) throws {
        guard !columns.isEmpty, columns.count <= 350, rows.count <= Self.rowLimit, columns.count * rows.count <= Self.cellLimit,
              rows.allSatisfy({ $0.count == columns.count }) else { throw AnalysisIssue("数据列数不一致或超过限制（350 列、5 万行、100 万单元格）。") }
        var used = Set<String>()
        self.columns = columns.enumerated().map { i, value in
            let label = value.isEmpty ? "列\(i+1)" : value.replacingOccurrences(of: "\0", with: "")
            var unique = label, suffix = 2
            while !used.insert(unique.lowercased()).inserted { unique = label + "_\(suffix)"; suffix += 1 }
            return unique
        }
        self.rows = rows
        self.partial = partial
    }

    static func parse(_ text: String, separator: Character? = nil) throws -> Self {
        guard text.utf8.count <= byteLimit else { throw AnalysisIssue("文件超过 24 MB，请缩小导出范围。") }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let first = normalized.prefix(while: { $0 != "\n" })
        let delim = separator ?? (first.contains("\t") ? "\t" : ",")
        var lines = [[String]](), row = [String](), token = "", quoted = false, closed = false, cells = 0
        func field() throws {
            row.append(token); cells += 1; token = ""; closed = false
            if row.count > 350 || cells > Self.cellLimit + 350 { throw AnalysisIssue("文件过宽或单元格过多。") }
        }
        func finish() throws {
            if row.isEmpty && token.isEmpty && !closed { return }
            try field()
            guard lines.count <= Self.rowLimit else { throw AnalysisIssue("最多导入 5 万行。") }
            if let header = lines.first, row.count != header.count { throw AnalysisIssue("第 \(lines.count+1) 行有 \(row.count) 列，表头为 \(header.count) 列。") }
            lines.append(row); row = []
        }
        var chars = normalized.dropFirst(normalized.first == "\u{feff}" ? 1 : 0).makeIterator()
        while let ch = chars.next() {
            if quoted {
                if ch == "\"" { quoted = false; closed = true } else { token.append(ch) }
            } else if ch == delim { try field() }
            else if ch == "\n" { try finish() }
            else if ch == "\"" && (token.isEmpty || closed) {
                if closed { token.append("\"") }
                quoted = true; closed = false
            } else if closed { throw AnalysisIssue("第 \(lines.count+1) 行的引号后有非分隔字符。") }
            else { token.append(ch) }
        }
        if quoted { throw AnalysisIssue("CSV 最后一个字段缺少结束引号。") }
        try finish()
        guard let head = lines.first else { throw AnalysisIssue("没有表头，请导入带标题行的 CSV 或 TSV。") }
        return try Self(columns: head, rows: Array(lines.dropFirst()))
    }

    func indices(filter: String, order: Int?, ascending: Bool) -> [Int] {
        let all = rows.indices.filter { i in filter.isEmpty || rows[i].contains { $0.localizedCaseInsensitiveContains(filter) } }
        guard let index = order, columns.indices.contains(index) else { return all }
        let numeric = Dictionary(uniqueKeysWithValues: all.compactMap { i in Self.number(rows[i][index]).map { (i,$0) } })
        return all.sorted { a,b in
            let x = ascending ? a : b, y = ascending ? b : a
            switch (numeric[x], numeric[y]) {
            case let (.some(v), .some(w)): return v == w ? a < b : v < w
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil):
                let c = rows[x][index].localizedStandardCompare(rows[y][index])
                return c == .orderedSame ? a < b : c == .orderedAscending
            }
        }
    }

    static func number(_ input: String) -> Double? {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (raw.hasSuffix("%") ? String(raw.dropLast()) : raw).replacingOccurrences(of: ",", with: "")
        guard let v = Double(value), v.isFinite else { return nil }
        return v
    }

    func csv(indices: [Int]) -> String {
        func escape(_ s: String) -> String {
            var t = s
            if let first = s.trimmingCharacters(in: .whitespacesAndNewlines).first, "=+-@".contains(first), Double(s) == nil {
                t = "'" + s
            }
            return "\"" + t.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return ([columns] + indices.map { rows[$0] }).map { $0.map(escape).joined(separator: ",") }.joined(separator: "\r\n")
    }
}

enum AnalysisSQL {
    struct Token {
        enum Kind { case space, word, quoted, comment, punctuation }
        let text: String
        let kind: Kind
        let range: NSRange
        var upper: String { text.uppercased() }
    }
    static let keywords: Set<String> = ["SELECT","WITH","DISTINCT","AS","ALL","WHERE","GROUP","BY","FROM","ORDER","ASC","DESC","LEFT","RIGHT","JOIN","INNER","OUTER","ON","LIMIT","OFFSET","UNION","CASE","WHEN","THEN","ELSE","END","AND","OR","IS","NULL","NOT","LIKE","IN","BETWEEN","HAVING","CAST","SUM","COUNT","AVG","MIN","MAX","OVER","PARTITION","TRUE","FALSE"]
    static let parts = try! NSRegularExpression(pattern: #"(?s)\s+|--[^\r\n]*|/\*.*?(?:\*/|\z)|'(?:''|[^'])*(?:'|\z)|"(?:""|[^"])*(?:"|\z)|\x60(?:\x60\x60|[^\x60])*(?:\x60|\z)|[a-zA-Z_][a-zA-Z0-9_$]*|\d+(?:\.\d+)?|."#)
    static func tokens(_ sql: String) -> [Token] {
        let s = sql as NSString
        return parts.matches(in: sql, range: NSRange(location: 0, length: s.length)).map { hit in
            let word = s.substring(with: hit.range)
            let first = word.first!
            let kind: Token.Kind
            if first.isWhitespace { kind = .space }
            else if word.hasPrefix("--") || word.hasPrefix("/*") { kind = .comment }
            else if first == "'" || first == "\"" || first.asciiValue == 96 { kind = .quoted }
            else if first.isLetter || first == "_" || first.isNumber { kind = .word }
            else { kind = .punctuation }
            return Token(text: word, kind: kind, range: hit.range)
        }
    }

    static func checked(_ text: String) throws -> String {
        guard !text.utf8.contains(0), text.utf8.count <= 256 * 1024, !text.contains("${") else {
            throw AnalysisIssue("请先填完模板参数，SQL 不得超过 256 KB。")
        }
        var ts = tokens(text).filter { $0.kind != .space && $0.kind != .comment }
        if ts.last?.text == ";" { ts.removeLast() }
        let denied: Set<String> = ["INSERT","UPDATE","DELETE","DROP","ALTER","TRUNCATE","CREATE","GRANT","REVOKE","MERGE","UPSERT","CALL","EXEC","EXECUTE","EXPORT","IMPORT","ATTACH","DETACH","PRAGMA","VACUUM","SET","RESET","USE","INTO","LOAD","LOAD_EXTENSION","WRITEFILE","READFILE","SHELL","COPY","UNLOAD","PUT","ADD","INSTALL","OPTIMIZE","MSCK","CACHE","UNCACHE","REFRESH","COMMIT","ROLLBACK","TRANSFORM","SCRIPT","MAPREDUCE","REDUCE"]
        guard let first = ts.first, ["SELECT","WITH"].contains(first.upper),
              ts.contains(where: { $0.kind == .word && $0.upper == "SELECT" }),
              !ts.enumerated().contains(where: { index, t in
                  t.text == ";" || (t.kind == .word && (denied.contains(t.upper) ||
                      (t.upper == "REPLACE" && (index + 1 == ts.count || ts[index + 1].text != "("))))
              }),
              !text.contains("/*!"), !text.contains("\\'"), !text.contains("\\\"") else {
            throw AnalysisIssue("LM 只提交单条 SELECT 或 WITH 查询，请移除写入语句、多语句或不明确的转义。")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func format(_ sql: String) -> String {
        var result = "", pending = false, depth = 0
        for token in tokens(sql) {
            if token.kind == .space { pending = true; continue }
            let newline = token.kind == .word && ["SELECT","FROM","WHERE","GROUP","ORDER","LIMIT","HAVING","UNION","LEFT","RIGHT","INNER"].contains(token.upper)
            if token.text == ")" { depth = max(0, depth - 1) }
            if newline && !result.isEmpty && !result.hasSuffix("\n") { result += "\n" + String(repeating: "  ", count: min(6, depth)) }
            else if pending && !result.isEmpty && !result.hasSuffix("\n") { result += " " }
            result += token.kind == .word && keywords.contains(token.upper) ? token.upper : token.text
            if token.text == "(" { depth += 1 }
            if token.text.hasPrefix("--") { result += "\n" }
            pending = false
        }
        return result
    }

    // A blank optional filter means all values, including NULL. Only elide standalone
    // equality predicates. Do not rewrite substrings, function arguments or quoted SQL.
    private static func applyingAllFilters(_ sql:String, values:[String:String]) throws -> String {
        let optional = ["app_ver_code","country","channel",AnalysisUserScope.key].filter { values[$0] == "" && sql.contains("${" + $0 + "}") }
        guard !optional.isEmpty else { return sql }
        let words = tokens(sql).filter { $0.kind != .space && $0.kind != .comment }
        let result = NSMutableString(string:sql)
        var replacements = [NSRange]()
        for start in words.indices where ["WHERE","AND"].contains(words[start].upper) {
            var i = start + 1
            guard i < words.count, words[i].kind == .word else { continue }
            let column = i
            i += 1
            while i + 1 < words.count, words[i].text == ".", words[i+1].kind == .word { i += 2 }
            guard i + 1 < words.count, words[i].text == "=" else { continue }
            i += 1
            if words[i].text == "$", i + 3 < words.count, words[i+1].text == "{",
               optional.contains(words[i+2].text), words[i+3].text == "}" {
                i += 3
            } else if !optional.contains(where:{ words[i].text == "'${" + $0 + "}'" }) { continue }
            guard i + 1 == words.count || ["AND","GROUP","HAVING","ORDER","LIMIT","UNION","OFFSET",")",";"].contains(words[i+1].upper) else { continue }
            replacements.append(NSUnionRange(words[column].range,words[i].range))
        }
        for range in replacements.reversed() { result.replaceCharacters(in:range,with:"1 = 1") }
        for key in optional where result.contains("${" + key + "}") {
            throw AnalysisIssue("参数 \(key) 选了全部。仅支持 WHERE 或 AND 后的简单等值条件，其他写法请填写具体值。")
        }
        return result as String
    }

    static func bind(_ sql: String, values: [String: String], tables: AnalysisEventTables = .init()) throws -> String {
        guard sql.utf8.count <= 262144 else { throw AnalysisIssue("SQL 不得超过 256 KB。") }
        guard let users = AnalysisUserScope(rawValue:values[AnalysisUserScope.key] ?? "") else {
            throw AnalysisIssue("请选择全部用户、新用户或老用户。")
        }
        var output = try applyingAllFilters(users.applying(to:sql,tables:tables),values:values)
        for (key,v) in values where output.contains("${" + key + "}") {
            guard key != "app_ver_code" || v.range(of: #"^[0-9]{1,12}$"#,options:.regularExpression) != nil else {
                throw AnalysisIssue("版本号请填写数字版本码。")
            }
            guard !v.isEmpty, v.range(of: #"^[a-zA-Z0-9_.:/% +\-]{1,180}$"#, options: .regularExpression) != nil else {
                throw AnalysisIssue("请检查参数 \(key)，使用非空的日期、版本、包名或筛选值。")
            }
            output = output.replacingOccurrences(of: "${" + key + "}", with: v)
        }
        if output.contains("${") { throw AnalysisIssue("有未替换的参数，请在编辑器中补全。") }
        return output
    }

    static func identifier(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    /// New in-memory connection for every run. Only the explicitly imported snapshot is available.
    static func local(_ sql: String, input: AnalysisGrid?) throws -> AnalysisGrid {
        let statement = try checked(sql)
        var handle: OpaquePointer?
        guard sqlite3_open(":memory:", &handle) == SQLITE_OK, let db = handle else { throw AnalysisIssue("无法创建本地查询。") }
        defer { sqlite3_close(db) }
        func issue() -> AnalysisIssue { AnalysisIssue(String(cString: sqlite3_errmsg(db))) }
        func exec(_ query: String) throws {
            guard sqlite3_exec(db,query,nil,nil,nil) == SQLITE_OK else { throw issue() }
        }
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 8_388_608)
        sqlite3_limit(db, SQLITE_LIMIT_COLUMN, 350)
        try exec("PRAGMA temp_store=MEMORY")
        if let grid = input {
            try exec("CREATE TABLE input (\(grid.columns.map { identifier($0) + " TEXT" }.joined(separator: ",")))")
            try exec("BEGIN")
            var insert: OpaquePointer?
            let placeholders = Array(repeating:"?", count:grid.columns.count).joined(separator:",")
            guard sqlite3_prepare_v2(db,"INSERT INTO input VALUES (\(placeholders))",-1,&insert,nil) == SQLITE_OK else { throw issue() }
            defer { sqlite3_finalize(insert) }
            for row in grid.rows {
                try Task.checkCancellation()
                for (index, value) in row.enumerated() {
                    guard sqlite3_bind_text(insert, Int32(index+1), value, Int32(value.utf8.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw issue() }
                }
                guard sqlite3_step(insert) == SQLITE_DONE else { throw issue() }
                sqlite3_reset(insert)
            }
            try exec("COMMIT")
        }
        try exec("PRAGMA query_only=ON")
        sqlite3_set_authorizer(db, { _, operation, _, name, _, _ in
            switch operation {
            case SQLITE_READ, SQLITE_SELECT, SQLITE_RECURSIVE: return SQLITE_OK
            case SQLITE_FUNCTION:
                if let name, ["load_extension","readfile","writefile"].contains(String(cString: name).lowercased()) { return SQLITE_DENY }
                return SQLITE_OK
            default: return SQLITE_DENY
            }
        }, nil)
        var end = Date().addingTimeInterval(12).timeIntervalSinceReferenceDate
        return try withUnsafeMutablePointer(to: &end) { deadline in
            sqlite3_progress_handler(db, 3000, { ctx in
                guard let ctx else { return 1 }
                return Task.isCancelled || Date.timeIntervalSinceReferenceDate > ctx.load(as: Double.self) ? 1 : 0
            }, deadline)
            defer { sqlite3_progress_handler(db, 0, nil, nil) }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db,statement,-1,&stmt,nil) == SQLITE_OK else { throw issue() }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_stmt_readonly(stmt) != 0 else { throw AnalysisIssue("本地仅允许读取。") }
            let cols = (0..<sqlite3_column_count(stmt)).map { String(cString:sqlite3_column_name(stmt,$0)) }
            var rows = [[String]](), bytes = 0
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                if rc == SQLITE_INTERRUPT { throw AnalysisIssue("查询已取消或超过 12 秒。") }
                guard rc == SQLITE_ROW else { throw issue() }
                if rows.count >= AnalysisGrid.rowLimit || (rows.count + 1) * cols.count > AnalysisGrid.cellLimit {
                    return try AnalysisGrid(columns: cols, rows: rows, partial: true)
                }
                var row = [String]()
                for i in 0..<Int32(cols.count) {
                    bytes += Int(sqlite3_column_bytes(stmt,i))
                    guard bytes <= AnalysisGrid.byteLimit else { throw AnalysisIssue("结果超过 24 MB，请缩小查询范围。") }
                    row.append(sqlite3_column_text(stmt,i).map { String(cString:$0) } ?? "NULL")
                }
                rows.append(row)
            }
            return try AnalysisGrid(columns:cols, rows:rows, partial:input?.partial == true)
        }
    }
}
