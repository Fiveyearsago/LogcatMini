import AppKit
import XCTest
import SwiftUI
import WebKit
@testable import LogcatMini

final class AnalysisTests: XCTestCase {
    private let fm = FileManager.default
    private func folder() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true).resolvingSymlinksInPath()
        try fm.createDirectory(at:url,withIntermediateDirectories:true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at:AnalysisNotebook.url(url))
            try? FileManager.default.removeItem(at:url)
        }
        return url
    }
    private func write(_ text:String,_ path:String,_ root:URL) throws {
        let file = root.appendingPathComponent(path)
        try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        try text.write(to:file,atomically:true,encoding:.utf8)
    }
}

extension AnalysisTests {
    @MainActor func testDataCakePageAdapterOnOfflineFixture() async throws {
        let url = AnalysisDataCake.console
        XCTAssertTrue(AnalysisDataCake.onConsole(url))
        XCTAssertTrue(AnalysisDataCake.onConsole(URL(string:url.absoluteString+"?workspace=test")))
        for s in ["http://www.datacake.cloud/data-analysis/query", "https://www.datacake.cloud.example.com/data-analysis/query",
                  "https://www.datacake.cloud:9000/data-analysis/query", "https://www.datacake.cloud/login"] {
            XCTAssertFalse(AnalysisDataCake.onConsole(URL(string:s)))
        }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame:NSRect(x:0,y:0,width:700,height:400),configuration:cfg)
        web.loadHTMLString("""
        <textarea placeholder="SQL"></textarea>
        <button onclick="window.count=(window.count||0)+1">运行</button>
        <table><thead><tr><th>日期</th><th>DAU</th></tr></thead>
        <tbody><tr><td>12/15</td><td>42</td></tr></tbody></table>
        """,baseURL:nil)
        for _ in 0..<100 where web.isLoading { try await Task.sleep(nanoseconds:30_000_000) }
        let prefix = "const visible=e=>e.getClientRects().length>0;\n"
        func apply(_ action:String,_ sql:String) async throws -> String? {
            try await web.callAsyncJavaScript(prefix+AnalysisDataCake.editorScript,arguments:["sql":sql,"action":action],in:nil,contentWorld:.page) as? String
        }
        let fill = try await apply("fill","SELECT 1")
        XCTAssertEqual(fill,"filled")
        let mismatch = try await apply("run","SELECT 2")
        XCTAssertEqual(mismatch,"mismatch")
        _ = try await web.evaluateJavaScript("document.querySelector('textarea').select()")
        let selected = try await apply("run","SELECT 1")
        XCTAssertEqual(selected,"selected")
        _ = try await web.evaluateJavaScript("document.querySelector('textarea').setSelectionRange(0,0)")
        let run = try await apply("run","SELECT 1")
        XCTAssertEqual(run,"requested")
        _ = try await web.evaluateJavaScript("document.body.appendChild(document.querySelector('button').cloneNode(true));void 0")
        let duplicate = try await apply("run","SELECT 1")
        XCTAssertEqual(duplicate,"button")
        let count = try await web.evaluateJavaScript("window.count")
        XCTAssertEqual(count as? Int,1)
        let grids = try await web.callAsyncJavaScript(prefix+AnalysisDataCake.gridScript,arguments:[:],in:nil,contentWorld:.page) as? [[String:Any]]
        XCTAssertEqual(grids?.first?["columns"] as? [String],["日期","DAU"])
        XCTAssertEqual(grids?.first?["rows"] as? [[String]],[["12/15","42"]])
    }

    @MainActor func testDocumentWebViewAndProjectImages() async throws {
        let path = try folder()
        let report = path.appendingPathComponent("docs/reports/中文 100%/report.md")
        try fm.createDirectory(at:report.deletingLastPathComponent(),withIntermediateDirectories:true)
        let image = report.deletingLastPathComponent().appendingPathComponent("plot.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:4,pixelsHigh:3,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0))
        try XCTUnwrap(bitmap.representation(using:.png,properties:[:])).write(to:image)
        let view = AnalysisMarkdown(root:path,file:report,content:"# 周报\n\n![图](plot.png)\n\n[查询](query.sql)\n\n## 复查",
                                    dark:false,size:14,anchor:nil,find:"",findID:0,open:{ _ in })
        let host = NSHostingView(rootView:view)
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:720,height:480),styleMask:[.titled],backing:.buffered,defer:false)
        window.contentView = host
        defer { window.contentView = nil }
        var width = 0
        for _ in 0..<80 {
            try await Task.sleep(nanoseconds:50_000_000)
            if let web = findWeb(host) {
                width = (try? await web.evaluateJavaScript("document.images[0]?.naturalWidth || 0")) as? Int ?? 0
                if width == 4 { break }
            }
        }
        let web = try XCTUnwrap(findWeb(host))
        let text = try await web.evaluateJavaScript("document.querySelector('h2')?.innerText")
        XCTAssertEqual(text as? String,"复查")
        let href = try await web.evaluateJavaScript("document.querySelector('a')?.href") as? String
        XCTAssertTrue(href?.hasSuffix("/query.sql") == true)
        XCTAssertEqual(width,4)
    }

    @MainActor private func findWeb(_ view:NSView) -> WKWebView? {
        if let web = view as? WKWebView { return web }
        for child in view.subviews { if let hit = findWeb(child) { return hit } }
        return nil
    }

    @MainActor func testAnalysisPanelAndAggregateCSVs() async throws {
        guard let project = ProcessInfo.processInfo.environment["LCQA_INTEGRATION_ROOT"],
              let path = ProcessInfo.processInfo.environment["LM_ANALYSIS_PREVIEW_DIR"] else { throw XCTSkip("Optional local previews") }
        let dir = URL(fileURLWithPath:path)
        let fixture = try folder().appendingPathComponent("DemoProject")
        let original = URL(fileURLWithPath:project)
        try fm.createDirectory(at:fixture.appendingPathComponent("docs"),withIntermediateDirectories:true)
        for name in ["docs/analytics","docs/reports"] { try fm.copyItem(at:original.appendingPathComponent(name),to:fixture.appendingPathComponent(name)) }
        for doc in try fm.contentsOfDirectory(at:original.appendingPathComponent("docs"),includingPropertiesForKeys:nil)
            where doc.pathExtension == "md" && doc.lastPathComponent.contains("ANALYTICS") {
            try fm.copyItem(at:doc,to:fixture.appendingPathComponent("docs").appendingPathComponent(doc.lastPathComponent))
        }
        let brands = try fm.contentsOfDirectory(atPath:original.appendingPathComponent("products").path)
        for brand in brands where fm.fileExists(atPath:original.appendingPathComponent("products/" + brand + "/product.json").path) {
            let name = "products/\(brand)/product.json"
            try write(String(contentsOf:original.appendingPathComponent(name),encoding:.utf8),name,fixture)
        }
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite); try? fm.removeItem(at:AnalysisNotebook.url(fixture)) }
        let m = AnalysisWorkspace(prefs:prefs)
        m.selectProject(fixture)
        for _ in 0..<60 where m.busy { try await Task.sleep(nanoseconds:40_000_000) }
        XCTAssertFalse(m.busy)
        XCTAssertTrue(m.problem.isEmpty)
        XCTAssertGreaterThanOrEqual(m.documents.count,5)
        let demoBrand = try XCTUnwrap(m.catalog.products.first { item in
            m.documents.filter { $0.products.contains(item.id) }.count >= 3 && m.catalog.versionCodes[item.package] != nil
        })
        m.selectBrand(demoBrand.id)
        XCTAssertGreaterThanOrEqual(m.documents.count,3)
        let report = try XCTUnwrap(m.documents.first(where: { $0.id.contains("DataCake") }))
        m.go(report)
        XCTAssertEqual(m.catalog.sourceTable(for:report)?.source,m.catalog.eventTables.history)
        let host = NSHostingView(rootView:AnalysisPanel(m:m,p:AppTheme.system.palette(for:.light),inspect:{ _ in }).environment(\.colorScheme,.light))
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1180,height:680),styleMask:[.titled],backing:.buffered,defer:false)
        window.appearance = NSAppearance(named:.aqua)
        window.contentView = host
        defer { window.contentView = nil; m.saveNow() }
        func capture(_ name:String) async throws {
            try await Task.sleep(nanoseconds:name == "reports" ? 900_000_000 : 360_000_000)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width,1040,name)
            XCTAssertLessThanOrEqual(host.fittingSize.height,590,name)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds))
            host.cacheDisplay(in:host.bounds,to:bitmap)
            try XCTUnwrap(bitmap.representation(using:.png,properties:[:])).write(to:dir.appendingPathComponent(name+".png"))
            if let web = findWeb(host), !web.isLoading, web.bounds.width > 50 {
                let config = WKSnapshotConfiguration()
                let snap = try await web.takeSnapshot(configuration:config)
                if let tiff = snap.tiffRepresentation, let png = NSBitmapImageRep(data:tiff)?.representation(using:.png,properties:[:]) {
                    try png.write(to:dir.appendingPathComponent(name+"-web.png"))
                }
            }
        }
        try await capture("reports")
        m.comparison = m.documents.first { $0.id != report.id }?.id
        try await capture("compare")
        m.section = .events
        m.eventID = m.events.first { $0.name == "reward_claim_success" }?.id
        try await capture("events")
        m.eventQuery(try XCTUnwrap(m.event))
        XCTAssertTrue(try m.prepared().contains(demoBrand.package))
        XCTAssertTrue(try m.prepared().contains("event_params['pve_cur']"))
        try await capture("query")
        m.userScope = .new
        XCTAssertTrue(try m.prepared().contains("UF_PortalInfo"))
        try await capture("new-user")
        let dark = AppTheme.system.palette(for:.dark)
        let pane = NSHostingView(rootView:AnalysisPanel(m:m,p:dark,inspect:{ _ in }).environment(\.colorScheme,.dark))
        let menu = NSHostingView(rootView:AnalysisPackageChoices(m:m,p:dark,dismiss:{}).environment(\.colorScheme,.dark))
        for (name,view,size) in [("parameters",pane as NSView,NSSize(width:1040,height:590)),("packages",menu as NSView,NSSize(width:492,height:230))] {
            let sample = NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:[.titled],backing:.buffered,defer:false)
            sample.appearance = NSAppearance(named:.darkAqua)
            sample.contentView = view
            defer { sample.contentView = nil }
            try await Task.sleep(nanoseconds:280_000_000)
            view.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(view.fittingSize.width,size.width,name)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in:view.bounds))
            view.cacheDisplay(in:view.bounds,to:bitmap)
            try XCTUnwrap(bitmap.representation(using:.png,properties:[:])).write(to:dir.appendingPathComponent(name+".png"))
        }
        m.section = .cake
        try await capture("console")
        let files = try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil).filter { $0.lastPathComponent.hasPrefix("aggregate") && $0.pathExtension == "csv" }.sorted { $0.path > $1.path }
        for url in files {
            m.importFile(url)
            for _ in 0..<40 where m.queryBusy { try await Task.sleep(nanoseconds:40_000_000) }
            XCTAssertTrue(m.problem.isEmpty)
            let grid = try XCTUnwrap(m.grid)
            let result = try AnalysisSQL.local("SELECT count(*) FROM input",input:grid)
            XCTAssertEqual(result.rows,[[String(grid.rows.count)]])
            XCTAssertGreaterThan(grid.rows.count,0)
        }
        print("LM aggregate CSV · \(files.count) imports and SQLite checks")
        if !files.isEmpty {
            try await capture("results")
            m.resultPlot = 1
            try await capture("line")
            m.resultPlot = 2
            try await capture("bar")
        }
    }
}

extension AnalysisTests {
    func testCatalogFlatFolderIsolationAndRefresh() throws {
        let root = try folder(), outside = try folder()
        try write(#"[{"id":"demo","package":"my.app","name":"Demo"}]"#,"docs/analytics/products.json",root)
        try write(#"[{"name":"sample","type":"Custom","sources":["Client:4"],"products":["demo"]}]"#,"docs/analytics/events.json",root)
        try write(#"[{"name":"sample","type":"Custom","parameters":["label"],"trigger":"seen"}]"#,"docs/analytics/event_details.json",root)
        try write("# Demo 周报","docs/reports/Demo_20261211-20261213.md",root)
        let dir = "docs/reports/20261218_复核/"
        try write("---\ntitle: '查询结果复核'\nproducts:\n  - demo\nstart: 20261211\nend: 20261212\n---\n# 业务\n正文",dir+"report.md",root)
        try write("SELECT 1",dir+"query.sql",root)
        try write("a,b\n1,2",dir+"result.csv",root)
        try write("private","hidden.md",outside)
        try fm.createSymbolicLink(at:root.appendingPathComponent(dir+"hidden.md"),withDestinationURL:outside.appendingPathComponent("hidden.md"))
        XCTAssertFalse(ProjectFiles.inside(root.appendingPathComponent(dir+"hidden.md"),root:root))
        let model = try XCTUnwrap(AnalysisCatalog.load(root))
        XCTAssertEqual(model.documents.count,2)
        let report = try XCTUnwrap(model.documents.first)
        XCTAssertEqual(report.title,"查询结果复核")
        XCTAssertEqual(report.period,"20261211 – 20261212")
        XCTAssertEqual(report.body,"# 业务\n正文")
        XCTAssertEqual(report.products,["demo"])
        XCTAssertEqual(report.related,[dir+"query.sql",dir+"result.csv"])
        XCTAssertEqual(model.documents.last?.date,"20261213")
        XCTAssertEqual(model.events.count,1)
        XCTAssertEqual(model.events.first?.sources,["Client:4"])
        XCTAssertEqual(model.events.first?.parameters,["label"])
        XCTAssertNil(AnalysisCatalog.load(root,ifChanged:model.stamp))
        try write("# changed","docs/reports/second.md",root)
        XCTAssertEqual(AnalysisCatalog.load(root,ifChanged:model.stamp)?.documents.count,3)
    }

    func testCSVQuotingSortingAndLimits() throws {
        let grid = try AnalysisGrid.parse("\u{feff}a,b,b,\r\n\"X,Y\",12,\"A\"\"B\",=formula\r\n\"x\ny\",2,,ok\r\n")
        XCTAssertEqual(grid.columns,["a","b","b_2","列4"])
        XCTAssertEqual(grid.rows[0],["X,Y","12","A\"B","=formula"])
        XCTAssertEqual(grid.rows[1][0],"x\ny")
        XCTAssertEqual(grid.indices(filter:"x",order:1,ascending:true),[1,0])
        XCTAssertEqual(grid.indices(filter:"formula",order:1,ascending:false),[0])
        let safe = try AnalysisGrid.parse(grid.csv(indices:[1,0]))
        XCTAssertEqual(safe.rows[1][3],"'=formula")
        XCTAssertEqual(try AnalysisGrid.parse("x\ty\n1\t2").columns,["x","y"])
        XCTAssertThrowsError(try AnalysisGrid.parse("x,y\n1"))
        XCTAssertThrowsError(try AnalysisGrid.parse("x,y\n\"1,2"))
        XCTAssertThrowsError(try AnalysisGrid.parse(String(repeating:"x,",count:351)))
        XCTAssertEqual(AnalysisGrid.number("1,243.50%"),1243.5)
        XCTAssertNil(AnalysisGrid.number("NaN"))
    }

    func testSQLiteAndSQLRestrictions() throws {
        let grid = try AnalysisGrid.parse("day,number\n一,2\n二,4\n一,1")
        let sql = "WITH d AS (SELECT day, sum(number) AS total FROM input GROUP BY day) SELECT * FROM d ORDER BY total DESC;"
        XCTAssertEqual(try AnalysisSQL.local(sql,input:grid).rows,[["二","4"],["一","3"]])
        let literal = "select 'a ; drop 值' as word -- this line stays a comment\nfrom input limit 1"
        XCTAssertEqual(try AnalysisSQL.local(AnalysisSQL.format(literal),input:grid).rows,[["a ; drop 值"]])
        XCTAssertEqual(try AnalysisSQL.local("select replace('xy','y','z')",input:nil).rows,[["xz"]])
        for rejected in ["", "UPDATE input SET a=2","WITH t AS (SELECT 1) DELETE FROM input","SELECT 1; SELECT 2",
                         "select 2 into a", "SELECT load_extension('x')", "SELECT 1 /*!DELETE*/", "SELECT 1;--hi\nDROP TABLE input"] {
            XCTAssertThrowsError(try AnalysisSQL.checked(rejected))
        }
        XCTAssertThrowsError(try AnalysisSQL.local("select \"load_extension\"('x')",input:nil))
        XCTAssertThrowsError(try AnalysisSQL.bind("select '${app_id}'",values:["app_id":"a' OR 1"]))
        XCTAssertThrowsError(try AnalysisSQL.bind("select ${app_ver_code}",values:["app_ver_code":"1 OR 1"]))
        XCTAssertThrowsError(try AnalysisSQL.bind("select ${missing}",values:[:]))
        XCTAssertTrue(try AnalysisSQL.local("select 1",input:AnalysisGrid(columns:["x"],rows:[],partial:true)).partial)
    }

    func testOfflineMarkdownAndSafety() {
        let html = ReportRenderer.html("""
        # 标题

        | day | n |
        | --- | --- |
        | Mon | 1 |

        ~~~sql
        SELECT 1
        ~~~

        ![ok](images/demo.png)
        ![denied](https://remote.invalid/x)
        [link](query.sql)
        [bad](javascript:alert)
        <script>alert(1)</script>
        """,dark:false,scale:15)
        for expected in ["id=\"section-0\"","<table>","<span class=\"keyword\">SELECT","src=\"images/demo.png\"","href=\"query.sql\""] {
            XCTAssertTrue(html.contains(expected),expected)
        }
        for denied in ["remote.invalid","<script>","href=\"javascript:"] { XCTAssertFalse(html.contains(denied)) }
    }

    @MainActor func testChangesFollowSelectedProjectOnly() async throws {
        let a = try folder(), b = try folder(), suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let m = AnalysisWorkspace(prefs:prefs)
        m.selectProject(a)
        m.edit("SELECT 1")
        m.notebook.stars = ["test"]
        m.notebook.params["start_ymd"] = "20261230"
        m.notebook.params["end_ymd"] = "20261201"
        m.edit("SELECT '${start_ymd}'")
        XCTAssertThrowsError(try m.prepared())
        m.edit("SELECT 3")
        m.local()
        m.selectProject(b)
        try await Task.sleep(nanoseconds:160_000_000)
        XCTAssertTrue(m.notebook.draft.isEmpty)
        XCTAssertTrue(m.notebook.history.isEmpty)
        XCTAssertNil(m.grid)
        m.selectProject(a)
        XCTAssertEqual(m.notebook.stars,["test"])
        XCTAssertEqual(m.notebook.draft,"SELECT 3")
        m.local()
        for _ in 0..<50 where m.queryBusy { try await Task.sleep(nanoseconds:40_000_000) }
        XCTAssertEqual(m.grid?.rows,[["3"]])
        m.ask()
        XCTAssertTrue(m.request.contains("docs/reports/YYYYMMDD_主题/"))
        XCTAssertTrue(m.request.contains("SELECT 3"))
        m.saveNow()
    }

    func testEventTablesOnlyUseUnambiguousProjectIdentifiers() throws {
        let root = try folder()
        func table(_ name: String, _ column: String, _ file: String) throws {
            try write("---\nsource: \(name)\ndate_column: \(column)\n---\n# Table", "docs/analytics/tables/" + file + ".md", root)
        }
        try table("demo.events", "server_date_ymd", "history")
        try table("demo.events_hour", "dt", "hours")
        try table("demo.events; DROP TABLE input", "server_date_ymd", "untrusted")
        let catalog = try XCTUnwrap(AnalysisCatalog.load(root))
        XCTAssertEqual(catalog.eventTables.history,"demo.events")
        XCTAssertEqual(catalog.eventTables.hourly,"demo.events_hour")
        try table("other.events", "server_date_ymd", "other")
        XCTAssertEqual(AnalysisCatalog.load(root)?.eventTables.history,"warehouse.events")
    }

    func testCoverageTemplatesWithoutAppColumn() throws {
        guard let path = ProcessInfo.processInfo.environment["LCQA_INTEGRATION_ROOT"] else { throw XCTSkip("Optional project integration") }
        let catalog = try XCTUnwrap(AnalysisCatalog.load(URL(fileURLWithPath:path,isDirectory:true)))
        // Physical table names and the Spark map lookup are the only SQLite adaptations.
        let events = try AnalysisGrid.parse("""
        server_date_ymd,dt,hour,app_id,app_ver_code,beyla_id,event_type,event_name,event_time,launch_times
        20261211,20261211,08,org.demo.mobile,12001,A,1,UF_PortalInfo,001,1
        20261211,20261211,08,org.demo.mobile,12001,A,2,sample,002,
        20261211,20261211,08,org.demo.mobile,12001,B,1,sample,003,
        20261211,20261211,08,org.other.demo,12001,C,1,UF_PortalInfo,004,1
        """)
        for name in ["每日活跃与首启","历史分区与版本","小时覆盖"] {
            let template = try XCTUnwrap(catalog.templates["docs/analytics/sql/" + name + ".sql"])
            for scope in AnalysisUserScope.allCases {
                let sql = try AnalysisSQL.bind(template,values:["app_id":"org.demo.mobile","app_ver_code":"12001",
                    "start_ymd":"20261211","end_ymd":"20261217","is_new_user":scope.rawValue],tables:catalog.eventTables)
                    .replacingOccurrences(of:catalog.eventTables.hourly,with:"input")
                    .replacingOccurrences(of:catalog.eventTables.history,with:"input")
                    .replacingOccurrences(of:"event_params['times']",with:"launch_times")
                let grid = try AnalysisSQL.local(sql,input:events)
                let users = scope == .all ? "2" : "1"
                let rows = scope == .all ? "3" : (scope == .new ? "2" : "1")
                let metrics = name == "每日活跃与首启" ? [users,scope == .returning ? "0" : "1"] :
                    (name == "小时覆盖" ? [rows] : [rows,users])
                let date = name == "小时覆盖" ? ["20261211","08"] : ["20261211"]
                XCTAssertEqual(grid.rows,[date + ["org.demo.mobile","12001"] + metrics],name + scope.title)
            }
        }
    }

    func testAnalyticsProjectWorkspace() throws {
        guard let path = ProcessInfo.processInfo.environment["LCQA_INTEGRATION_ROOT"] else { throw XCTSkip("Optional project integration") }
        let catalog = try XCTUnwrap(AnalysisCatalog.load(URL(fileURLWithPath:path,isDirectory:true)))
        XCTAssertEqual(catalog.warnings,[])
        XCTAssertGreaterThanOrEqual(Set(catalog.products.map(\.id)).count,5)
        XCTAssertGreaterThanOrEqual(catalog.documents.filter { $0.section == .reports }.count,5)
        XCTAssertGreaterThanOrEqual(catalog.documents.filter { $0.section == .metrics }.count,3)
        XCTAssertGreaterThanOrEqual(catalog.documents.filter { $0.section == .tables }.count,2)
        XCTAssertGreaterThanOrEqual(catalog.events.count,338)
        let event = try XCTUnwrap(catalog.events.first { $0.name == "reward_claim_success" })
        XCTAssertFalse(event.parameters.isEmpty)
        XCTAssertFalse(event.sources.isEmpty)
        XCTAssertGreaterThanOrEqual(catalog.templates.count,4)
        for (path,sql) in catalog.templates {
            if path.hasPrefix("docs/analytics/sql/") || path.hasSuffix("task_funnel_v2.sql") {
                for scope in [AnalysisUserScope.new,.returning] {
                    let scoped = try AnalysisSQL.bind(sql,values:["app_id":"test.app","app_ver_code":"10000","start_ymd":"20261201","end_ymd":"20261202","is_new_user":scope.rawValue],tables:catalog.eventTables)
                    XCTAssertTrue(scoped.contains("UF_PortalInfo"),path)
                    XCTAssertTrue(scoped.contains(scope == .new ? "INNER JOIN" : "LEFT JOIN"),path)
                    XCTAssertTrue(scoped.contains(path.contains("小时覆盖") ? "ev.dt = first_day.dt" : "ev.server_date_ymd = first_day.server_date_ymd"),path)
                    XCTAssertNoThrow(try AnalysisSQL.checked(scoped))
                }
            }
            let bound = try AnalysisSQL.bind(sql,values:["app_id":"test.app","app_ver_code":"10000","start_ymd":"20261201","end_ymd":"20261202"])
            XCTAssertNoThrow(try AnalysisSQL.checked(bound))
        }
        for doc in catalog.documents.filter({$0.section == .reports}) {
            XCTAssertTrue(ReportRenderer.html(doc.body,dark:true,scale:16).contains("<table>"),doc.id)
        }
        print("LM integration · \(catalog.products.count) products · \(catalog.documents.count) documents · \(catalog.events.count) events · \(catalog.templates.count) SQL templates")
    }
}

extension AnalysisTests {
    /// Opt in only. No existing website data, login, SQL or user-supplied text is used.
    @MainActor func testPublicDataCakeLoginWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["LM_DATACAKE_SMOKE"] == "1" else { throw XCTSkip("Optional live DataCake sign-in page") }
        let cake = AnalysisDataCake()
        cake.start(store:.nonPersistent())
        defer { cake.close() }
        let web = try XCTUnwrap(cake.web)
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1050,height:680),styleMask:[.titled],backing:.buffered,defer:false)
        window.contentView = web
        defer { window.contentView = nil }
        var loaded = false
        for _ in 0..<120 {
            try await Task.sleep(nanoseconds:250_000_000)
            guard web.url?.host == AnalysisDataCake.console.host, web.url?.scheme == "https", !web.isLoading else { continue }
            let form = try? await web.evaluateJavaScript("!!document.querySelector('input[type=password]') && document.body.innerText.length > 0")
            if form as? Bool == true { loaded = true; break }
        }
        XCTAssertTrue(loaded,"Sign-in form did not render")
        XCTAssertNil(cake.submitted)
        do { try await cake.apply("SELECT 1",run:false); XCTFail("Sign-in is not an editor") }
        catch { XCTAssertFalse(AnalysisDataCake.onConsole(web.url)) }
    }
}

extension AnalysisTests {
    @MainActor func testSQLPackageSelectionAndDefaults() async throws {
        let root = try folder()
        try write(#"{"productId":"a","identity":{"appName":"Alpha","applicationId":"org.demo.alpha","versionCode":31}}"#,"products/a/product.json",root)
        try write(#"{"productId":"b","identity":{"appName":"Beta","applicationId":"org.demo.beta","versionCode":"42"},"ui":{"displayName":"Beta App"}}"#,"products/b/product.json",root)
        try write(#"[{"id":"old","package":"org.archive","name":"Archive"},{"id":"legacy","package":"org.legacy","name":"Legacy","versionCode":100}]"#,"docs/analytics/products.json",root)
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let m = AnalysisWorkspace(prefs:prefs)
        m.selectProject(root,package:"org.demo.beta")
        for _ in 0..<60 where m.busy { try await Task.sleep(nanoseconds:40_000_000) }
        XCTAssertEqual(m.catalog.products.count,4)
        XCTAssertEqual(m.queryProduct?.name,"Beta App")
        XCTAssertEqual(m.param("app_id"),"org.demo.beta")
        XCTAssertEqual(m.param("app_ver_code"),"42")
        XCTAssertEqual(m.versionSource,"项目默认")
        XCTAssertEqual(m.catalog.packages(matching:"alpha").map(\.package),["org.demo.alpha"])
        XCTAssertEqual(m.catalog.packages(matching:"ORG.DEMO").map(\.name),["Alpha","Beta App"])
        let start = m.param("start_ymd"), end = m.param("end_ymd")
        XCTAssertEqual(start.count,8)
        XCTAssertLessThan(start,end)
        m.edit("SELECT '${app_id}', ${app_ver_code}")
        XCTAssertEqual(try m.prepared(),"SELECT 'org.demo.beta', 42")
        m.setParameter("app_ver_code","85")
        m.choosePackage("org.demo.alpha")
        XCTAssertEqual(m.brand?.id,"a")
        XCTAssertEqual(try m.prepared(),"SELECT 'org.demo.alpha', 31")
        m.selectBrand("b")
        XCTAssertEqual(m.versionSource,"手动")
        XCTAssertEqual(m.param("app_ver_code"),"85")
        m.choosePackage("dev.vendor.manual")
        XCTAssertNil(m.brand)
        XCTAssertEqual(m.param("app_id"),"dev.vendor.manual")
        XCTAssertEqual(m.param("app_ver_code"),"")
        m.choosePackage("xx' OR 1")
        XCTAssertEqual(m.queryPackage,"dev.vendor.manual")
        m.choosePackage("org.legacy")
        XCTAssertEqual(m.param("app_ver_code"),"100")
        m.choosePackage("org.archive")
        XCTAssertEqual(m.versionSource,"不限")
        m.edit("SELECT * FROM input WHERE app_id = '${app_id}' AND app_ver_code = ${app_ver_code} AND country = '${country}'")
        XCTAssertEqual(try m.prepared(),"SELECT * FROM input WHERE app_id = 'org.archive' AND 1 = 1 AND 1 = 1")
        m.selectBrand("a")
        m.setParameter("country","US")
        m.setParameter("channel","GOOGLEPLAY")
        m.setParameter("start_ymd","20200101")
        m.setParameter("app_ver_code","99")
        m.resetParameters()
        XCTAssertEqual(m.queryPackage,"org.demo.alpha")
        XCTAssertEqual(m.param("start_ymd"),start)
        XCTAssertEqual(m.param("end_ymd"),end)
        XCTAssertEqual(m.param("app_ver_code"),"31")
        XCTAssertEqual(m.param("country"),"")
        XCTAssertEqual(m.param("channel"),"")
        m.selectBrand("b")
        m.saveNow()
        let restored = AnalysisWorkspace(prefs:prefs)
        restored.selectProject(root)
        for _ in 0..<60 where restored.busy { try await Task.sleep(nanoseconds:40_000_000) }
        XCTAssertEqual(restored.queryPackage,"org.demo.beta")
        XCTAssertEqual(restored.param("app_ver_code"),"85")
    }

    func testOptionalSQLFiltersIncludeAllOrUseExactValue() throws {
        let source = try AnalysisGrid.parse("country,channel,app_ver_code\nBR,store,3\nUS,store,2\nUS,custom,3")
        let sql = "SELECT count(*) FROM input t WHERE t.country = '${country}' AND t.channel='${channel}' AND app_ver_code = ${app_ver_code};"
        let defaults = ["country":"","channel":"","app_ver_code":""]
        let bound = try AnalysisSQL.bind(sql,values:defaults)
        XCTAssertEqual(try AnalysisSQL.local(bound,input:source).rows,[["3"]])
        let filtered = try AnalysisSQL.bind(sql,values:["country":"US","channel":"store","app_ver_code":""])
        XCTAssertEqual(try AnalysisSQL.local(filtered,input:source).rows,[["1"]])
        for ambiguous in ["SELECT '${country}'","SELECT * FROM input WHERE lower(country)='${country}'",
                          "SELECT * FROM input WHERE country = '${country}' OR channel = 'store'",
                          "SELECT * FROM input WHERE country <> '${country}'"] {
            XCTAssertThrowsError(try AnalysisSQL.bind(ambiguous,values:defaults))
        }
        XCTAssertThrowsError(try AnalysisSQL.bind("SELECT '${app_id}'",values:["app_id":""]))
        XCTAssertEqual(try AnalysisSQL.bind("SELECT 4 WHERE app_id='my.app' AND country='US'",values:defaults),
                       "SELECT 4 WHERE app_id='my.app' AND country='US'")
    }

    @MainActor func testMigratesOldSQLVersionToMatchingPackage() async throws {
        let root = try folder()
        try write(#"[{"id":"old","package":"org.archive","name":"Archive"},{"id":"b","package":"org.beta","name":"Beta","versionCode":5}]"#,"docs/analytics/products.json",root)
        var old = AnalysisNotebook()
        old.params = ["app_id":"org.archive","app_ver_code":"77"]
        try old.write(root)
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let m = AnalysisWorkspace(prefs:prefs)
        m.selectProject(root)
        for _ in 0..<60 where m.busy { try await Task.sleep(nanoseconds:40_000_000) }
        XCTAssertEqual(m.param("app_ver_code"),"77")
        m.choosePackage("org.beta")
        XCTAssertEqual(m.param("app_ver_code"),"5")
        m.choosePackage("org.archive")
        XCTAssertEqual(m.param("app_ver_code"),"77")
        m.saveNow()
    }
}

extension AnalysisTests {
    @MainActor func testDataCakeComponentScopedMonacoAndDraftVerification() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame:NSRect(x:0,y:0,width:900,height:560),configuration:config)
        // Structure of the live query view. No global window.monaco. The outer component and
        // the child editor share a CSS class, and background tabs remain in the document.
        web.loadHTMLString(#"""
            <button onclick="window.other=true">运行</button>
            <section class="query-tab">
                <textarea placeholder="SQL 搜索">keep</textarea>
                <div class="run-btn"><button class="run" onclick="window.runs++">运行</button></div>
                <div id="hidden" class="monaco-editor content" style="display:none"></div>
                <div id="active" class="monaco-editor content"><div class="monaco-editor">SQL</div></div>
                <div id="preview" class="monaco-editor content">只读预览</div>
            </section>
            <script>
            window.runs=0; window.other=false; window.writes=0;
            function mount(id,readOnly){
                const host=document.getElementById(id);
                const vm=host.__vue__={
                    $el:host,executeType:true,readOnly,language:'sql',value:'original',model:'original',
                    monacoEditor:{
                        getDomNode:()=>host.firstElementChild||host,
                        getRawOptions:()=>({readOnly:vm.readOnly}),
                        getValue:()=>vm.model,
                        getSelections:()=>[{isEmpty:()=>!vm.selected}],
                        focus:()=>{}
                    },
                    setCode(s){
                        window.writes++;vm.model=s;
                        if(!vm.stale)Promise.resolve().then(()=>vm.value=s);
                    }
                };
                return vm;
            }
            window.main=mount('active',false);
            window.back=mount('hidden',false);
            window.previewVM=mount('preview',true);
            </script>
            """#,baseURL:nil)
        for _ in 0..<100 where web.isLoading { try await Task.sleep(nanoseconds:30_000_000) }
        let sample = "SELECT '中文' AS note,\r\n42 AS value"
        func apply(_ action:String, _ sql:String? = nil) async throws -> String? {
            let prefix = "const visible=e=>e.getClientRects().length>0 && getComputedStyle(e).visibility!=='hidden';\n"
            return try await web.callAsyncJavaScript(prefix+AnalysisDataCake.editorScript,
                arguments:["action":action,"sql":sql ?? sample],in:nil,contentWorld:.page) as? String
        }
        func mutate(_ js:String) async throws { _ = try await web.evaluateJavaScript(js+"; void 0") }
        let filled = try await apply("fill")
        XCTAssertEqual(filled,"filled")
        let intact = try await web.evaluateJavaScript("window.runs===0 && !window.other && window.writes===1 && window.back.value==='original' && window.previewVM.value==='original' && document.querySelector('textarea').value==='keep'")
        XCTAssertEqual(intact as? Bool,true)
        let check = try await apply("check",sample.replacingOccurrences(of:"\r\n",with:"\n"))
        XCTAssertEqual(check,"match")
        try await mutate("main.selected=true")
        let selected = try await apply("run")
        XCTAssertEqual(selected,"selected")
        try await mutate("main.selected=false")
        let run = try await apply("run")
        XCTAssertEqual(run,"requested")
        try await mutate("document.getElementById('hidden').style.display='block'")
        let ambiguous = try await apply("fill")
        XCTAssertEqual(ambiguous,"multiple")
        try await mutate("document.getElementById('hidden').style.display='none';main.readOnly=true")
        let locked = try await apply("fill")
        XCTAssertEqual(locked,"readonly")
        try await mutate("main.readOnly=false;main.executeType=false")
        let compare = try await apply("fill")
        XCTAssertEqual(compare,"readonly")
        try await mutate("main.executeType=true;main.stale=true")
        let rejected = try await apply("fill","SELECT 99")
        XCTAssertEqual(rejected,"verify")
        let mismatch = try await apply("run","SELECT 99")
        XCTAssertEqual(mismatch,"mismatch")
        try await mutate("document.querySelector('.query-tab').style.display='none'")
        let history = try await apply("fill")
        XCTAssertEqual(history,"tab")
        try await mutate("document.querySelector('.query-tab').style.display='block';document.querySelectorAll('.content').forEach(n=>n.remove())")
        let pending = try await apply("fill")
        XCTAssertEqual(pending,"component")
        let untouched = try await web.evaluateJavaScript("window.runs===1 && !window.other && window.writes===2 && document.querySelector('textarea').value==='keep'")
        XCTAssertEqual(untouched as? Bool,true)
    }
}

extension AnalysisTests {
    @MainActor func testEventDayUserScopeWithRepeatedLaunchAndPackageChange() throws {
        let model = AnalysisWorkspace(prefs:UserDefaults(suiteName:UUID().uuidString)!)
        model.choosePackage("org.demo.app")
        model.setParameter("start_ymd","20261211")
        model.setParameter("end_ymd","20261212")
        let event = AnalysisEvent(type:"Custom",name:"sample",module:"",trigger:"",notes:"",screenshot:"",
                                  parameters:[],products:[],sources:[])
        model.eventQuery(event)
        let data = try AnalysisGrid.parse("""
        server_date_ymd,app_id,beyla_id,app_ver_code,event_name,event_time,launch_times
        20261211,org.demo.app,A,1,sample,001,
        20261211,org.demo.app,A,1,UF_PortalInfo,002,1
        20261211,org.demo.app,A,1,UF_PortalInfo,003,1
        20261211,org.demo.app,A,1,sample,002,
        20261211,org.demo.app,A,2,sample,004,
        20261211,org.demo.app,B,1,UF_PortalInfo,001,2
        20261211,org.demo.app,B,1,sample,005,
        20261211,org.other.app,B,1,UF_PortalInfo,001,1
        20261211,org.demo.app,,1,sample,005,
        20261212,org.demo.app,A,1,sample,006,
        """)
        let original = model.notebook.draft
        for scope in AnalysisUserScope.allCases {
            model.userScope = scope
            let expanded = try model.prepared()
            XCTAssertEqual(model.notebook.draft,original)
            XCTAssertEqual(expanded.contains("UF_PortalInfo"),scope != .all)
            let runnable = expanded.replacingOccurrences(of:"warehouse.events",with:"input")
                .replacingOccurrences(of:"event_params['times']",with:"launch_times")
            let result = try AnalysisSQL.local(runnable,input:data)
            switch scope {
            case .all:
                XCTAssertEqual(result.rows.map { $0[3] },["3","1","1"])
            case .new:
                XCTAssertEqual(result.rows,[["20261211","org.demo.app","1","1","1"],["20261211","org.demo.app","2","1","1"]])
            case .returning:
                XCTAssertEqual(result.rows,[["20261211","org.demo.app","1","1","1"],["20261212","org.demo.app","1","1","1"]])
            }
        }
        model.resetParameters()
        XCTAssertEqual(model.userScope,.all)
    }

    @MainActor func testChangingScopeAfterFillPreservesManualEdits() throws {
        let model = AnalysisWorkspace(prefs:UserDefaults(suiteName:UUID().uuidString)!)
        model.choosePackage("org.demo.app")
        model.eventQuery(AnalysisEvent(type:"Custom",name:"sample",module:"",trigger:"",notes:"",screenshot:"",
                                       parameters:[],products:[],sources:[]))
        let original = model.notebook.draft
        let unfiltered = try model.prepared()
        try model.fillParameters()
        XCTAssertEqual(model.notebook.unfilledSQL,original)
        model.userScope = .new
        XCTAssertTrue(model.notebook.draft.contains("INNER JOIN"))
        let saved = try JSONEncoder().encode(model.notebook)
        model.notebook = try JSONDecoder().decode(AnalysisNotebook.self,from:saved)
        model.userScope = .returning
        XCTAssertTrue(model.notebook.draft.contains("LEFT JOIN"))
        XCTAssertFalse(model.notebook.draft.contains("INNER JOIN"))
        model.resetParameters()
        XCTAssertEqual(model.notebook.draft,unfiltered)
        model.userScope = .new
        model.notebook.draft += " LIMIT 5"
        let edited = model.notebook.draft
        XCTAssertNil(model.notebook.unfilledSQL)
        model.userScope = .returning
        XCTAssertEqual(try model.prepared(),edited)
        model.edit("SELECT * FROM input WHERE is_new_user = ${is_new_user}")
        try model.fillParameters()
        model.userScope = .new
        XCTAssertEqual(model.notebook.draft,"SELECT * FROM input WHERE is_new_user = 1")
        model.userScope = .all
        XCTAssertEqual(model.notebook.draft,"SELECT * FROM input WHERE 1 = 1")
    }

    func testUserScopePlaceholderAndFixedSQL() throws {
        let template = "SELECT count(*) FROM input WHERE is_new_user = ${is_new_user}"
        let data = try AnalysisGrid.parse("is_new_user\n1\n1\n0")
        for (code,expected) in [("","3"),("1","2"),("0","1")] {
            let query = try AnalysisSQL.bind(template,values:["is_new_user":code])
            XCTAssertEqual(try AnalysisSQL.local(query,input:data).rows,[[expected]])
        }
        XCTAssertThrowsError(try AnalysisSQL.bind(template,values:["is_new_user":"2"]))
        let fixed = "SELECT * FROM warehouse.events WHERE app_id='test.app'"
        XCTAssertEqual(AnalysisUserScope.new.applying(to:fixed),fixed)
        let unrelated = "SELECT * FROM input WHERE dt BETWEEN '${start_ymd}' AND '${end_ymd}' AND app_id='${app_id}'"
        XCTAssertEqual(AnalysisUserScope.returning.applying(to:unrelated),unrelated)
    }

    @MainActor func testDataCakeVisiblePageOnlyIgnoresMetadataAndHiddenTabs() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame:NSRect(x:0,y:0,width:900,height:550),configuration:config)
        web.loadHTMLString("""
        <section class="query-tab">
          <table><thead><tr><th>元数据</th></tr></thead><tbody><tr><td>other</td></tr></tbody></table>
          <section class="query-result" style="display:none"><table class="resultTable el-table">
            <thead><tr><th>hidden</th></tr></thead><tbody><tr><td>ignore</td></tr></tbody></table></section>
          <section class="query-result"><div class="resultTable el-table">
            <div class="el-table__header-wrapper"><table><thead><tr><th>序号</th><th>day</th><th>pv</th><th class="gutter"></th></tr></thead></table></div>
            <div class="el-table__body-wrapper"><table><tbody><tr><td>1</td><td>20261213</td><td>21</td></tr></tbody></table></div>
          </div></section>
        </section>
        """,baseURL:nil)
        for _ in 0..<100 where web.isLoading { try await Task.sleep(nanoseconds:30_000_000) }
        let script = "const visible=e=>e.getClientRects().length>0;\n"+AnalysisDataCake.gridScript
        let result = try await web.callAsyncJavaScript(script,arguments:[:],in:nil,contentWorld:.page) as? [[String:Any]]
        XCTAssertEqual(result?.count,1)
        XCTAssertEqual(result?.first?["columns"] as? [String],["day","pv"])
        XCTAssertEqual(result?.first?["rows"] as? [[String]],[["20261213","21"]])
    }

    @MainActor func testWebKitCSVDownloadAutomaticallyImportsFile() async throws {
        let root = try folder(), suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let model = AnalysisWorkspace(prefs:prefs)
        model.selectProject(root)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame:NSRect(x:0,y:0,width:640,height:480),configuration:config)
        web.navigationDelegate = model.cake
        let url = root.appendingPathComponent("download.csv")
        model.cake.chooseDownload = { _ in url }
        web.loadHTMLString("<html><body><a download='sample.csv'>Download</a></body></html>",baseURL:nil)
        for _ in 0..<100 where web.isLoading { try await Task.sleep(nanoseconds:30_000_000) }
        _ = try await web.evaluateJavaScript(#"""
        const a = document.querySelector('a');
        a.href=URL.createObjectURL(new Blob(['region,pv\nBR,7\nUS,11\n'],{type:'text/csv'}));
        a.click();
        """#)
        for _ in 0..<100 where model.grid == nil && model.problem.isEmpty { try await Task.sleep(nanoseconds:50_000_000) }
        XCTAssertTrue(model.problem.isEmpty,model.problem)
        XCTAssertEqual(model.gridURL,url,model.cake.message)
        XCTAssertEqual(model.grid?.rows,[["BR","7"],["US","11"]])
        XCTAssertEqual(model.input?.columns,["region","pv"])
        XCTAssertEqual(model.section,.results)
    }
}
