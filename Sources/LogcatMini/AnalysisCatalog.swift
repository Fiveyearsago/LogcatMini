import Foundation
import CryptoKit

enum AnalysisSection: String, CaseIterable, Identifiable {
    case reports = "分析报告", events = "埋点字典", reference = "埋点文档", tables = "数据底表", metrics = "指标口径"
    case sql = "SQL 工作区", results = "查询结果", cake = "DataCake"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .reports: return "doc.text.magnifyingglass"
        case .events: return "point.3.connected.trianglepath.dotted"
        case .reference: return "book"
        case .tables: return "cylinder.split.1x2"
        case .metrics: return "function"
        case .sql: return "chevron.left.forwardslash.chevron.right"
        case .results: return "tablecells"
        case .cake: return "globe"
        }
    }
    var documents: Bool { [.reports, .reference, .tables, .metrics].contains(self) }
}

struct AnalysisIssue: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

enum ProjectFiles {
    static func inside(_ url: URL, root: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let folder = root.standardizedFileURL.resolvingSymlinksInPath().path
        return folder != "/" && path.hasPrefix(folder + "/")
    }

    static func relative(_ url: URL, to root: URL) -> String {
        String(url.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        let attrs = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attrs.isRegularFile == true, (attrs.fileSize ?? Int.max) <= limit else {
            throw AnalysisIssue("文件不是常规文件或超出 \(limit / 1_048_576) MB 限制。")
        }
        return try Data(contentsOf: url, options: [.mappedIfSafe])
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

struct AnalysisDocument: Identifiable, Equatable {
    let id: String
    let section: AnalysisSection
    let title, body, date, topic, source, period: String
    let attributes: [String: String]
    let products: [String]
    let related: [String]
    let modified: Date

    // Existing single-file reports need no front matter. The optional header deliberately accepts
    // only scalar fields and simple lists, with no object construction, includes or executable tags.
    static func header(_ raw: String) -> ([String: String], String) {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        if text.first == "\u{feff}" { text.removeFirst() }
        guard text.hasPrefix("---\n"), let end = text.dropFirst(4).prefix(16384).range(of: "\n---\n") else { return ([:], text) }
        var fields = [String: String](), last = ""
        let quote = CharacterSet(charactersIn: " \t\"'")
        for line in text[text.index(text.startIndex, offsetBy: 4)..<end.lowerBound].split(separator: "\n") {
            let clean = line.trimmingCharacters(in: .whitespaces)
            if clean.hasPrefix("- "), !last.isEmpty {
                fields[last] = [fields[last] ?? "", String(clean.dropFirst(2)).trimmingCharacters(in: quote)].filter { !$0.isEmpty }.joined(separator: ",")
            } else if let colon = clean.firstIndex(of: ":") {
                last = String(clean[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                fields[last] = String(clean[clean.index(after: colon)...]).trimmingCharacters(in: quote)
            }
        }
        return (fields, String(text[end.upperBound...]))
    }

    init(path: String, section: AnalysisSection, text: String, modified: Date, brands: [QAProduct], files: Set<String>) {
        self.id = path
        self.section = section
        self.modified = modified
        let (meta, markdown) = Self.header(text)
        body = markdown
        attributes = meta
        let file = (path as NSString).lastPathComponent
        let dir = (path as NSString).deletingLastPathComponent
        let heading = markdown.split(separator: "\n").first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)) }
        title = meta["title"] ?? heading ?? (file as NSString).deletingPathExtension
        let derived = path.range(of: #"20\d{6}(?:[-_~]20\d{6})?"#, options: .regularExpression).map { String(path[$0]) } ?? ""
        let start = meta["start"] ?? meta["start_date"] ?? ""
        let end = meta["end"] ?? meta["end_date"] ?? ""
        period = meta["period"] ?? ([start, end].filter { !$0.isEmpty }.isEmpty ? derived : [start,end].filter { !$0.isEmpty }.joined(separator: " – "))
        date = meta["date"] ?? meta["generated_at"] ?? String(derived.suffix(8))
        topic = meta["topic"] ?? meta["type"] ?? ["复核", "周报", "日报", "新用户", "对比"].first(where: { path.contains($0) }) ?? ""
        source = meta["source"] ?? meta["table"] ?? ""
        let explicit = [meta["products"],meta["product"],meta["package"],meta["app_id"]].compactMap { $0 }.joined(separator: ",")
        let hints = (path + " " + (heading ?? "") + " " + String(markdown.prefix(1500))).lowercased().replacingOccurrences(of:" ",with:"")
        let tags = explicit.split(separator:",").map { $0.trimmingCharacters(in:CharacterSet(charactersIn:"[] \"'")).lowercased().replacingOccurrences(of:" ",with:"") }
        if !tags.isEmpty {
            products = tags.contains("all") ? [] : tags.map { tag in
                brands.first { b in [b.name,b.id,b.package].contains { $0.lowercased().replacingOccurrences(of:" ",with:"") == tag } }?.id ?? tag
            }
        } else if section == .reports {
            products = brands.filter { product in
                [product.name, product.package, product.id].contains { !$0.isEmpty && hints.contains($0.lowercased().replacingOccurrences(of:" ",with:"")) }
            }.map(\.id)
        } else { products = [] }
        var links = Set<String>()
        if dir.hasPrefix("docs/reports/") {
            for f in files where (f as NSString).deletingLastPathComponent == dir && f != path &&
                ["sql","csv","tsv","png","jpg","jpeg","webp"].contains((f as NSString).pathExtension.lowercased()) { links.insert(f) }
        }
        let stem = (path as NSString).deletingPathExtension
        for ext in ["sql", "csv", "tsv"] where files.contains(stem + "." + ext) { links.insert(stem + "." + ext) }
        for k in ["query","sql","csv","result","results","attachments"] {
            for part in (meta[k] ?? "").split(separator: ",") {
                let link = part.trimmingCharacters(in: CharacterSet(charactersIn: "[] \t\"'"))
                let full = (dir as NSString).appendingPathComponent(link)
                if files.contains(full) { links.insert(full) } else if files.contains(link) { links.insert(link) }
            }
        }
        related = links.sorted()
    }
}

struct AnalysisEvent: Identifiable {
    let type, name, module, trigger, notes, screenshot: String
    let parameters, products, sources: [String]
    var id: String { type + "/" + name }
    var searchable: String { ([name, type, module, trigger, notes] + parameters + sources).joined(separator: " ") }
}

struct AnalysisCatalog {
    var products = [QAProduct]()
    var versionCodes = [String:String]()

    func packages(matching filter:String) -> [QAProduct] {
        let text = filter.trimmingCharacters(in:.whitespacesAndNewlines)
        return products.filter { text.isEmpty || $0.name.localizedCaseInsensitiveContains(text) || $0.package.localizedCaseInsensitiveContains(text) }
    }
    var documents = [AnalysisDocument]()
    var events = [AnalysisEvent]()
    var templates = [String: String]()
    var warnings = [String]()
    var stamp = ""

    var eventTables = AnalysisEventTables()

    func sourceTable(for document:AnalysisDocument) -> AnalysisDocument? {
        guard document.section == .reports else { return nil }
        let tables = documents.filter { $0.section == .tables && !$0.source.isEmpty }
        if document.source.isEmpty {
            return tables.first { $0.source == eventTables.history && document.body.contains($0.source) }
                ?? tables.first { document.body.contains($0.source) }
        }
        return tables.first { $0.source == document.source || $0.title.contains(document.source) }
    }

    static func inventory(_ root: URL) -> [String: Date] {
        let fm = FileManager.default
        var dates = [String: Date]()
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .contentModificationDateKey, .isRegularFileKey, .isDirectoryKey]
        for path in ["docs/reports","docs/analytics","products","docs"] {
            let directory = root.appendingPathComponent(path)
            guard ProjectFiles.inside(directory, root: root),
                  let list = fm.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
                                           options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _,_ in true }) else { continue }
            for case let url as URL in list {
                if Task.isCancelled { return [:] }
                guard let v = try? url.resourceValues(forKeys: keys), v.isSymbolicLink != true else { list.skipDescendants(); continue }
                if v.isDirectory == true {
                    if path == "docs" || path == "products" && list.level >= 2 { list.skipDescendants() }
                    continue
                }
                let name = url.lastPathComponent.lowercased()
                if path == "docs" && !(name.contains("analytics") || name.contains("埋点") || name.contains("ua_events") || name.contains("pve_event")) { continue }
                if path == "products" && name != "product.json" { continue }
                guard v.isRegularFile == true, ["md","markdown","json","csv","tsv","sql","png","jpg","jpeg","webp","gif"].contains(url.pathExtension.lowercased()) else { continue }
                dates[ProjectFiles.relative(url, to: root)] = v.contentModificationDate ?? .distantPast
            }
        }
        return dates
    }

    static func load(_ root: URL, ifChanged old: String = "") -> Self? {
        let files = inventory(root)
        let stamp = ProjectFiles.hash(files.keys.sorted().map { $0 + ":" + String(files[$0]!.timeIntervalSince1970) }.joined(separator: "\n"))
        if old == stamp || Task.isCancelled { return nil }
        var result = Self()
        result.stamp = stamp
        func data(_ path: String) throws -> Data {
            let url = root.appendingPathComponent(path)
            guard ProjectFiles.inside(url, root: root) else { throw AnalysisIssue("文件超出项目目录") }
            return try ProjectFiles.read(url, limit: 5 * 1_048_576)
        }
        func objects(_ path: String) -> [[String: Any]] {
            if files[path] == nil { return [] }
            do {
                guard let rows = try JSONSerialization.jsonObject(with: data(path)) as? [[String: Any]] else { throw AnalysisIssue("需要 JSON 数组") }
                return rows
            } catch { result.warnings.append(path + " · " + error.localizedDescription); return [] }
        }
        func readVersion(_ value:Any?, for package:String) {
            let code = (value as? Int).map(String.init) ?? value as? String ?? ""
            if code.range(of:#"^[1-9][0-9]{0,11}$"#, options:.regularExpression) != nil { result.versionCodes[package] = code }
        }
        for f in files.keys.sorted() where f.hasPrefix("products/") && f.hasSuffix("/product.json") {
            guard let blob = try? data(f), let spec = try? JSONSerialization.jsonObject(with: blob) as? [String: Any],
                  let id = spec["productId"] as? String, let identity = spec["identity"] as? [String: Any],
                  let package = identity["applicationId"] as? String, let name = identity["appName"] as? String else { continue }
            readVersion(identity["versionCode"],for:package)
            result.products.append(.init(id: id, package: package, name: (spec["ui"] as? [String: Any])?["displayName"] as? String ?? name))
        }
        for spec in objects("docs/analytics/products.json") {
            guard let id = spec["id"] as? String, let package = spec["package"] as? String, let name = spec["name"] as? String,
                  !result.products.contains(where: { $0.id == id }) else { continue }
            readVersion(spec["versionCode"],for:package)
            result.products.append(.init(id: id, package: package, name: name))
        }
        let names = Set(files.keys)
        var budget = 32 * 1_048_576
        for path in names.sorted(by: { files[$0]! > files[$1]! }) {
            let ext = (path as NSString).pathExtension.lowercased()
            guard ["md","markdown","sql"].contains(ext) else { continue }
            if budget <= 0 { result.warnings.append("索引达到 32 MB，部分较早文档未加载。"); break }
            do {
                let bytes = try data(path)
                guard let text = String(data: bytes, encoding: .utf8) else { throw AnalysisIssue("需要 UTF-8 编码") }
                budget -= bytes.count
                if ext == "sql" { result.templates[path] = text; continue }
                let section: AnalysisSection = path.hasPrefix("docs/reports/") ? .reports :
                    path.hasPrefix("docs/analytics/tables/") ? .tables : path.hasPrefix("docs/analytics/metrics/") ? .metrics : .reference
                result.documents.append(.init(path: path, section: section, text: text, modified: files[path]!, brands: result.products, files: names))
            } catch { result.warnings.append(path + " · " + error.localizedDescription) }
        }
        result.eventTables = AnalysisEventTables(result.documents)
        result.documents.sort {
            let a = $0.date.filter(\.isNumber).prefix(8), b = $1.date.filter(\.isNumber).prefix(8)
            return a != b ? a > b : $0.modified > $1.modified
        }
        var dictionary = [String: [String: Any]](), order = [String]()
        for file in ["events", "event_details", "ad_sdk_events"] {
            for row in objects("docs/analytics/\(file).json") {
                guard let name = row["name"] as? String else { continue }
                let type = row["type"] as? String ?? (file == "ad_sdk_events" ? "Ad SDK" : "Custom")
                let key = type + "/" + name
                if dictionary[key] == nil { order.append(key) }
                dictionary[key, default: [:]].merge(row) { _, new in new }
                dictionary[key]?["type"] = type
            }
        }
        result.events = order.compactMap { key in
            guard let e = dictionary[key], let name = e["name"] as? String, let type = e["type"] as? String else { return nil }
            func field(_ key: String) -> String { e[key] as? String ?? "" }
            return AnalysisEvent(type: type, name: name, module: field("module").isEmpty ? type : field("module"),
                                 trigger: field("trigger"), notes: field("notes"), screenshot: field("screenshot"),
                                 parameters: e["parameters"] as? [String] ?? [], products: e["products"] as? [String] ?? [],
                                 sources: e["sources"] as? [String] ?? [field("source")].filter { !$0.isEmpty })
        }
        return result
    }
}
