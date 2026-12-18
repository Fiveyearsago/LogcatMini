import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AnalysisNotebook: Codable {
    struct Query: Identifiable, Codable {
        var id = UUID()
        var date = Date()
        let label: String
        let sql: String
        let engine: String
    }
    var stars = Set<String>()
    var favorites = [Query]()
    var history = [Query]()
    // Only a draft that still matches the last fill may be regenerated automatically.
    var unfilledSQL: String?
    var draft = "" {
        didSet { if oldValue != draft { unfilledSQL = nil } }
    }
    var brand = ""
    var params = [String:String]()
    var fontSize = 15

    static func url(_ root: URL) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LogcatMini/Analysis", isDirectory:true)
            .appendingPathComponent(ProjectFiles.hash(root.resolvingSymlinksInPath().path) + ".json")
    }
    static func read(_ root: URL) -> Self {
        guard let data = try? Data(contentsOf: url(root)), let book = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return book
    }
    func write(_ root: URL) throws {
        let file = Self.url(root)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes:[.posixPermissions:0o700])
        try JSONEncoder().encode(self).write(to:file,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:file.path)
    }
}

@MainActor final class AnalysisWorkspace: ObservableObject {
    @Published var section = AnalysisSection.reports {
        didSet {
            if section != oldValue { search = ""; topic = ""; eventType = ""; month = ""; comparison = nil; onlyFavorites = false; eventID = nil; selectedID = nil }
        }
    }
    @Published private(set) var root: URL?
    @Published private(set) var catalog = AnalysisCatalog()
    @Published var notebook = AnalysisNotebook() { didSet { scheduleSave() } }
    @Published var search = ""
    @Published var topic = ""
    @Published var month = ""
    @Published var eventType = ""
    @Published var onlyFavorites = false
    @Published var selectedID: String?
    @Published var eventID: String?
    @Published var comparison: String?
    @Published var notice = ""
    @Published var problem = ""
    @Published var busy = false
    @Published var grid: AnalysisGrid?
    @Published var gridName = ""
    @Published var resultPlot = 0
    @Published var gridDate = Date()
    @Published var input: AnalysisGrid?
    @Published var inputName = ""
    @Published private(set) var gridURL: URL?
    private var gridQuery: String?
    @Published var request = ""
    @Published var showRequest = false
    @Published var recent = [String]()
    @Published var queryBusy = false
    let cake = AnalysisDataCake()
    private var saveWork: Task<Void,Never>?, loading: Task<AnalysisCatalog?,Never>?, job: Task<AnalysisGrid,Error>?
    private var generation = UUID(), queryID = UUID()
    private let prefs: UserDefaults
    private var restoring = false
    private var linkedPackage = ""
    init(prefs: UserDefaults = .standard) {
        self.prefs = prefs
        recent = prefs.stringArray(forKey:"LM.analytics.roots") ?? []
    }
    func start(linked: URL?, package: String) {
        guard root == nil else { return }
        let paths = recent + [prefs.string(forKey:"lcqa.trustedProject"), linked?.path].compactMap { $0 }
        if let first = paths.first(where:{ !$0.isEmpty && FileManager.default.fileExists(atPath:$0+"/docs") }) {
            selectProject(URL(fileURLWithPath:first), package:package)
        }
    }
    func pickProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.prompt = "选择工程"; panel.message = "选择含 docs/reports 或 docs/analytics 的项目目录"
        if panel.runModal() == .OK, let url = panel.url { selectProject(url) }
    }
    func selectProject(_ url: URL, package: String = "") {
        let folder = url.standardizedFileURL.resolvingSymlinksInPath()
        guard folder.path != "/", (try? folder.resourceValues(forKeys:[.isDirectoryKey]))?.isDirectory == true else { problem = "项目目录不可用。"; return }
        if root == folder { refresh(); return }
        if saveWork != nil { saveNow() }
        generation = UUID(); loading?.cancel(); cancelQuery(); cake.close()
        restoring = true
        linkedPackage = package
        root = folder; section = .reports; catalog = .init(); selectedID = nil; eventID = nil; comparison = nil
        search = ""; month = ""; topic = ""; eventType = ""; onlyFavorites = false
        gridURL = nil; gridQuery = nil; grid = nil; input = nil; inputName = ""; gridName = ""; notice = ""; problem = ""; request = ""; showRequest = false
        recent = Array(([folder.path] + recent.filter { $0 != folder.path }).prefix(12))
        prefs.set(recent, forKey:"LM.analytics.roots")
        notebook = AnalysisNotebook.read(folder)
        restoring = false
        cake.completed = { [weak self] url in self?.importFile(url) }
        refresh(initialPackage:package)
    }
    func refresh(automatic: Bool = false, initialPackage: String = "") {
        guard let root, !automatic || !busy else { return }
        let id = UUID(); generation = id
        let old = automatic ? catalog.stamp : ""
        loading?.cancel()
        let worker = Task.detached(priority: automatic ? .utility : .userInitiated) { AnalysisCatalog.load(root, ifChanged:old) }
        loading = worker
        if !automatic { busy = true }
        Task { [weak self] in
            let next = await worker.value
            guard let self, self.generation == id, self.root == root else { return }
            self.busy = false
            guard let next else { return }
            self.catalog = next
            if !next.products.contains(where: { $0.id == self.notebook.brand }) && !self.notebook.brand.isEmpty { self.notebook.brand = "" }
            if let other = self.comparison, !next.documents.contains(where: { $0.id == other }) { self.comparison = nil }
            if !initialPackage.isEmpty && self.notebook.brand.isEmpty && !FileManager.default.fileExists(atPath:AnalysisNotebook.url(root).path),
               let p = next.products.first(where:{ $0.package == initialPackage }), next.documents.contains(where:{ $0.section == .reports && $0.products.contains(p.id) }) {
                self.notebook.brand = p.id
            }
            // Early versions stored one version override per project. Bind it to its original package.
            if let old = self.notebook.params["app_ver_code"], !self.queryPackage.isEmpty {
                self.notebook.params["app_ver_code"] = nil
                if !old.isEmpty { self.setParameter("app_ver_code",old) }
            }
            if automatic { self.notice = "已更新项目资料" }
            if !next.warnings.isEmpty { self.problem = next.warnings.prefix(3).joined(separator:"\n") }
        }
    }
    func saveNow() {
        saveWork?.cancel(); saveWork = nil
        guard let root else { return }
        do { try notebook.write(root) } catch { problem = "本地记录保存失败 · " + error.localizedDescription }
    }
    private func scheduleSave() {
        guard !restoring, root != nil else { return }
        saveWork?.cancel()
        saveWork = Task { [weak self] in
            try? await Task.sleep(nanoseconds:350_000_000)
            if !Task.isCancelled { self?.saveNow() }
        }
    }
    var brand: QAProduct? { catalog.products.first { $0.id == notebook.brand } }
    func matches(_ products:[String]) -> Bool {
        notebook.brand.isEmpty || products.isEmpty || products.contains(notebook.brand)
    }
    func count(_ item:AnalysisSection) -> Int {
        if item == .events { return catalog.events.filter { matches($0.products) }.count }
        return catalog.documents.filter { $0.section == item && matches($0.products) }.count
    }
    var baseDocuments: [AnalysisDocument] {
        catalog.documents.filter { $0.section == section && matches($0.products) }
    }
    var documents: [AnalysisDocument] {
        baseDocuments.filter { d in
            (!onlyFavorites || notebook.stars.contains(d.id)) && (topic.isEmpty || d.topic == topic) &&
            (month.isEmpty || d.date.filter(\.isNumber).hasPrefix(month)) &&
            (search.isEmpty || [d.title,d.body,d.id,d.source,d.period].contains { $0.localizedCaseInsensitiveContains(search) })
        }
    }
    var document: AnalysisDocument? { let docs = documents; return docs.first(where: { $0.id == selectedID }) ?? docs.first }
    var events: [AnalysisEvent] {
        catalog.events.filter { e in
            matches(e.products) &&
            (eventType.isEmpty || e.type == eventType || e.module == eventType) &&
            (search.isEmpty || e.searchable.localizedCaseInsensitiveContains(search))
        }
    }
    var event: AnalysisEvent? { let choices = events; return choices.first(where: { $0.id == eventID }) ?? choices.first }

    func selectBrand(_ id:String) {
        guard notebook.brand != id else { return }
        let previous = queryPackage
        notebook.brand = id
        notebook.params["app_id"] = id.isEmpty && !previous.isEmpty ? previous : nil
        topic = ""; month = ""; comparison = nil; eventID = nil; selectedID = nil; eventType = ""
        if !notebook.draft.isEmpty {
            notice = "已切换产品。SQL 中的固定包名及版本保持原样，请核对后执行。"
        }
    }
    func go(_ doc: AnalysisDocument) {
        section = doc.section; onlyFavorites = false; topic = ""; month = ""; search = ""; comparison = nil
        if !doc.products.isEmpty && !doc.products.contains(notebook.brand) { selectBrand("") }
        selectedID = doc.id
    }
    func open(_ url: URL) {
        guard let root, ProjectFiles.inside(url, root:root) else { problem = "链接不在所选工程内。"; return }
        let path = ProjectFiles.relative(url,to:root)
        if let doc = catalog.documents.first(where:{ $0.id == path }) { go(doc); return }
        guard FileManager.default.fileExists(atPath:url.path) else { problem = "未找到 \(path)"; return }
        switch url.pathExtension.lowercased() {
        case "sql": if let sql = try? String(data:ProjectFiles.read(url, limit:262144), encoding:.utf8) { edit(sql) } else { problem = "请确认 SQL 为 UTF-8 且不超过 256 KB。" }
        case "csv","tsv": importFile(url)
        case "md","markdown":
            if let data = try? ProjectFiles.read(url,limit:5_242_880), let body = String(data:data,encoding:.utf8) {
                let doc = AnalysisDocument(path:path,section:.reference,text:body,modified:Date(),brands:catalog.products,files:[])
                catalog.documents.append(doc); go(doc)
            } else { problem = "无法读取 Markdown。" }
        case "png","jpg","jpeg","webp","gif": NSWorkspace.shared.open(url)
        default: NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(text,forType:.string) { notice = "已复制" }
    }
    func edit(_ sql: String) {
        if notebook.draft != sql && !notebook.draft.isEmpty { record("切换前的草稿", sql:notebook.draft, engine:"草稿") }
        notebook.unfilledSQL = nil
        notebook.draft = sql; section = .sql
    }
    func record(_ label: String, sql: String, engine: String) {
        guard !sql.isEmpty, sql.utf8.count <= 262144 else { return }
        notebook.history.insert(.init(label:label,sql:sql,engine:engine), at:0)
        notebook.history = Array(notebook.history.prefix(80))
    }
    var queryPackage: String {
        if let brand { return brand.package }
        if let last = notebook.params["app_id"], !last.isEmpty { return last }
        if catalog.products.contains(where:{ $0.package == linkedPackage }) { return linkedPackage }
        return catalog.products.first?.package ?? ""
    }
    var queryProduct: QAProduct? { catalog.products.first { $0.package == queryPackage } }
    var versionKey: String { "app_ver_code/" + queryPackage }
    var versionSource: String {
        if param("app_ver_code").isEmpty { return "不限" }
        return notebook.params[versionKey] != nil ? "手动" : "项目默认"
    }
    func choosePackage(_ package:String) {
        let value = package.trimmingCharacters(in:.whitespacesAndNewlines)
        if let item = catalog.products.first(where:{ $0.package == value }) {
            selectBrand(item.id)
        } else {
            guard Self.validPackage(value) else { return }
            selectBrand("")
            notebook.params["app_id"] = value
        }
    }
    static func validPackage(_ value:String) -> Bool {
        value.utf8.count <= 180 && value.range(of:#"^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$"#,options:.regularExpression) != nil
    }
    func setParameter(_ key:String,_ value:String) {
        if key == "app_id" { choosePackage(value); return }
        notebook.params[key == "app_ver_code" ? versionKey : key] = value
    }
    var userScope: AnalysisUserScope {
        get { AnalysisUserScope(rawValue:param(AnalysisUserScope.key)) ?? .all }
        set {
            guard newValue != userScope else { return }
            setParameter(AnalysisUserScope.key,newValue.rawValue)
            if let template = notebook.unfilledSQL,
               template.contains(AnalysisUserScope.placeholder) || AnalysisUserScope.source(in:template,tables:catalog.eventTables) != nil {
                refreshFilledDraft()
            }
        }
    }
    func resetParameters() {
        var params = notebook.params
        for key in ["start_ymd","end_ymd","country","channel",AnalysisUserScope.key,"app_ver_code",versionKey] { params[key] = nil }
        notebook.params = params
        problem = ""; notice = "已恢复当前包的默认查询参数"
        refreshFilledDraft()
    }
    func param(_ key: String) -> String {
        if key == "app_id" { return queryPackage }
        if key == "app_ver_code" { return notebook.params[versionKey] ?? catalog.versionCodes[queryPackage] ?? "" }
        if let v = notebook.params[key] { return v }
        if ["start_ymd","end_ymd"].contains(key) {
            let f = DateFormatter(); f.locale = Locale(identifier:"en_US_POSIX"); f.dateFormat = "yyyyMMdd"
            return f.string(from:Calendar.current.date(byAdding:.day,value:key == "start_ymd" ? -7 : -1,to:Date()) ?? Date())
        }
        return ""
    }
    func fillParameters() throws {
        let template = notebook.unfilledSQL ?? notebook.draft
        let filled = try prepare(template)
        if notebook.unfilledSQL == nil && template != filled { record("填参前的草稿",sql:template,engine:"草稿") }
        notebook.draft = filled
        notebook.unfilledSQL = template.contains("${") ? template : nil
    }
    private func refreshFilledDraft() {
        guard let template = notebook.unfilledSQL else { return }
        do { try fillParameters() }
        catch {
            // Keep invalid parameters visible for correction without leaving stale SQL ready to run.
            notebook.draft = template
            problem = error.localizedDescription
        }
    }
    func prepared() throws -> String { try prepare(notebook.draft) }
    private func prepare(_ query: String) throws -> String {
        let keys = ["start_ymd","end_ymd","app_id","app_ver_code","country","channel",AnalysisUserScope.key]
        let values = Dictionary(uniqueKeysWithValues:keys.map { ($0,param($0)) })
        if query.contains("$"+"{start_ymd}") || query.contains("$"+"{end_ymd}") {
            let f = DateFormatter(); f.locale = Locale(identifier:"en_US_POSIX"); f.dateFormat = "yyyyMMdd"; f.isLenient = false
            guard let from = f.date(from:param("start_ymd")), let to = f.date(from:param("end_ymd")),
                  f.string(from:from) == param("start_ymd"), f.string(from:to) == param("end_ymd"), from <= to else { throw AnalysisIssue("日期请使用 yyyyMMdd，开始日不得晚于结束日。") }
        }
        return try AnalysisSQL.checked(AnalysisSQL.bind(query,values:values,tables:catalog.eventTables))
    }
    func eventQuery(_ e: AnalysisEvent) {
        let pve = ["VE_Show","VE_Click","Popup_Show","Popup_Click"].contains(e.type)
        let name = (pve ? e.type : e.name).replacingOccurrences(of:"'",with:"''")
        let detail = pve ? "\n  AND event_params['pve_cur'] = '" + e.name.replacingOccurrences(of:"'",with:"''") + "'" : ""
        edit("""
        SELECT server_date_ymd, app_id, app_ver_code, COUNT(*) AS pv,
               COUNT(DISTINCT beyla_id) AS uv
        FROM \(catalog.eventTables.history)
        WHERE server_date_ymd BETWEEN '${start_ymd}' AND '${end_ymd}'
          AND app_id = '${app_id}'
          AND event_name = '\(name)'\(detail)
          AND trim(beyla_id) <> ''
        GROUP BY server_date_ymd, app_id, app_ver_code
        ORDER BY server_date_ymd, app_ver_code
        """)
    }
    func present(_ result: AnalysisGrid, name: String, asInput: Bool, source: URL? = nil, query: String? = nil) {
        gridURL = source; gridQuery = query
        grid = result; gridName = name; gridDate = Date(); resultPlot = 0
        if asInput { input = result; inputName = name }
        problem = ""; notice = ""; section = .results
    }
    func importFile(_ url: URL) {
        runJob(title:url.lastPathComponent, query:nil, source:url) {
            let data = try ProjectFiles.read(url,limit:AnalysisGrid.byteLimit)
            let utf16 = data.starts(with:[0xff,0xfe]) || data.starts(with:[0xfe,0xff])
            guard let text = String(data:data,encoding:utf16 ? .utf16 : .utf8), !text.utf8.contains(0) else { throw AnalysisIssue("请导出为 UTF-8 或带 BOM 的 UTF-16 文本。") }
            return try AnalysisGrid.parse(text,separator:url.pathExtension.lowercased()=="tsv" ? "\t" : ",")
        }
    }
    func pickResult() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText,.tabSeparatedText,.plainText]
        if panel.runModal() == .OK, let url = panel.url { importFile(url) }
    }
    func pasteResult() {
        guard let text = NSPasteboard.general.string(forType:.string) else { problem = "剪贴板中没有带表头的表格。"; return }
        runJob(title:"剪贴板",query:nil) { try AnalysisGrid.parse(text) }
    }
    func local() {
        do {
            let sql = try prepared(), data = input
            runJob(title:"本地 SQLite",query:sql) { try AnalysisSQL.local(sql,input:data) }
        } catch { problem = error.localizedDescription }
    }
    func cancelQuery() {
        queryID = UUID(); job?.cancel(); job = nil; queryBusy = false
    }
    private func runJob(title: String, query: String?, source: URL? = nil, _ operation: @escaping @Sendable () throws -> AnalysisGrid) {
        cancelQuery(); problem = ""; queryBusy = true
        let token = queryID, worker = Task.detached(priority:.userInitiated,operation:operation)
        job = worker
        Task { [weak self] in
            let response = await worker.result
            guard let self, self.queryID == token else { return }
            self.queryBusy = false; self.job = nil
            switch response {
            case let .success(grid):
                if let query { self.record("完成 · \(grid.rows.count) 行",sql:query,engine:"SQLite") }
                self.present(grid,name:title,asInput:query == nil,source:source,query:query)
            case let .failure(error):
                if let query { self.record("失败",sql:query,engine:"SQLite") }
                self.problem = error.localizedDescription
            }
        }
    }
    func attachCSV() {
        guard let grid else { return }
        let panel = NSSavePanel()
        panel.title = "确认表格已脱敏后保存完整快照"
        panel.allowedContentTypes = [.commaSeparatedText]; panel.nameFieldStringValue = "result.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try grid.csv(indices:Array(grid.rows.indices)).write(to:url,atomically:true,encoding:.utf8)
            request += "\n\n本地结果快照（全部已加载行） " + url.path
        } catch { problem = error.localizedDescription }
    }
    func ask() {
        guard let root else { return }
        var context = ["请分析项目 \(root.path) 的数据。"]
        if let brand { context.append("产品为 \(brand.name)，包名 \(brand.package)。") }
        if section.documents, let doc = document {
            context += ["参考 \(doc.id)，统计窗口 \(doc.period.isEmpty ? "沿用原报告" : doc.period)。"]
            if !doc.related.isEmpty { context.append("关联资料 " + doc.related.joined(separator:"、")) }
            if let comparison { context.append("对照 \(comparison)，先比较数据源、分区覆盖和指标口径。") }
        } else if section == .events, let event {
            context.append("分析 \(event.type) / \(event.name) 的触发位置、适用版本、上报量和去重人数。")
        } else if section == .results, let grid {
            if let gridURL { context.append("请读取本地文件 " + gridURL.path + "，先核对表头和行数。") }
            if let gridQuery { context.append("本地 SQLite 查询（input 为导入的表格）\n" + gridQuery) }
            if grid.partial { context.append("当前结果仅为局部快照，不能据此推断全量。") }
            context.append("正在查看 \(gridName)，\(grid.rows.count) 行。字段有 " + grid.columns.joined(separator:"、") + "。")
        }
        if [.sql,.cake].contains(section) {
            if brand == nil, !queryPackage.isEmpty { context.append("SQL 参数包名为 " + queryPackage + "，请核对实际查询条件。") }
            context.append("SQL 草稿（尚未确认结果）\n" + ((try? prepared()) ?? notebook.draft))
        }
        context.append("请分析关键变化与原因，标出数据不完整的日期、缺失字段和未验证的推断，给出复查步骤。")
        context.append("遵循 docs/analytics/README.md（如有）中的报告约定，在 docs/reports/YYYYMMDD_主题/ 新建 report.md，注明标题、产品、版本、时间范围、数据源、指标口径和查询时间。保留 query.sql 及脱敏的聚合 result.csv，不覆盖旧报告，不保存凭据和用户级明细。")
        request = context.joined(separator:"\n\n"); showRequest = true
    }
}
