import AppKit
import SwiftUI
import WebKit

private struct AnalysisEditor: NSViewRepresentable {
    @Binding var text: String
    let palette: ThemePalette
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let view = NSTextView.scrollableTextView()
        let editor = view.documentView as! NSTextView
        editor.delegate = context.coordinator
        editor.isRichText = false; editor.allowsUndo = true
        editor.font = .monospacedSystemFont(ofSize:13,weight:.regular)
        editor.textContainerInset = NSSize(width:12,height:12)
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.usesFindBar = true
        return view
    }
    func updateNSView(_ view:NSScrollView,context:Context) {
        guard let editor = view.documentView as? NSTextView else { return }
        let c = context.coordinator
        c.owner = self
        guard editor.string != text || c.theme != palette.id else { return }
        c.theme = palette.id
        if editor.string != text { editor.string = text; editor.undoManager?.removeAllActions(withTarget:editor); editor.scrollToBeginningOfDocument(nil) }
        editor.backgroundColor = palette.nsCanvas; editor.insertionPointColor = palette.nsText
        editor.textColor = palette.nsText
        c.highlight(editor)
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var owner: AnalysisEditor
        var theme = ""
        var pending: DispatchWorkItem?
        init(_ editor:AnalysisEditor) { owner = editor }
        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            owner.text = editor.string
            pending?.cancel()
            let work = DispatchWorkItem { [weak self,weak editor] in
                if let editor { self?.highlight(editor) }
            }
            pending = work
            DispatchQueue.main.asyncAfter(deadline:.now()+0.12,execute:work)
        }
        func highlight(_ view:NSTextView) {
            guard let manager = view.layoutManager else { return }
            manager.removeTemporaryAttribute(.foregroundColor,forCharacterRange:NSRange(location:0,length:(view.string as NSString).length))
            guard view.string.utf8.count <= 262144 else { return }
            for token in AnalysisSQL.tokens(view.string) {
                let color: NSColor
                switch token.kind {
                case .comment: color = owner.palette.nsMuted
                case .quoted: color = owner.palette.dark ? .systemMint : NSColor(srgbRed:0.08,green:0.43,blue:0.29,alpha:1)
                case .word where AnalysisSQL.keywords.contains(token.upper): color = owner.palette.nsAccent
                default: continue
                }
                manager.addTemporaryAttribute(.foregroundColor,value:color,forCharacterRange:token.range)
            }
        }
    }
}

struct AnalysisPackageChoices: View {
    @ObservedObject var m: AnalysisWorkspace
    let p: ThemePalette
    let dismiss: () -> Void
    @State private var filter = ""
    @FocusState private var searching: Bool
    private var value: String { filter.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var rows: [QAProduct] { m.catalog.packages(matching:value) }
    private var custom: Bool {
        AnalysisWorkspace.validPackage(value) && !rows.contains { $0.package == value }
    }
    private func choose(_ package:String) {
        m.choosePackage(package)
        dismiss()
    }
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            TextField("搜索产品名、包名，或输入自定义包名",text:$filter)
                .textFieldStyle(.roundedBorder).focused($searching)
                .onSubmit {
                    if let exact = rows.first(where:{ $0.package == value }) { choose(exact.package) }
                    else if custom { choose(value) }
                    else if rows.count == 1 { choose(rows[0].package) }
                }
            if rows.isEmpty && !custom {
                Text("未找到产品，可输入完整包名后按回车。").foregroundColor(p.muted).font(.callout)
            }
            if !rows.isEmpty {
                ScrollView {
                    VStack(spacing:2) {
                        ForEach(rows) { item in
                            let current = item.package == m.queryPackage
                            Button { choose(item.package) } label: {
                                HStack(spacing:10) {
                                    Image(systemName:"checkmark").opacity(current ? 1 : 0).frame(width:14)
                                    Text(item.name).font(.body.weight(.medium)).frame(width:102,alignment:.leading)
                                    Text(item.package).font(.callout.monospaced()).lineLimit(1).minimumScaleFactor(0.78)
                                    Spacer(minLength:0)
                                }.padding(.horizontal,8).frame(height:32).contentShape(Rectangle())
                                    .foregroundColor(current ? p.accent : p.text)
                                    .background(current ? p.accent.opacity(0.12) : .clear).cornerRadius(6)
                            }.buttonStyle(.plain).help(item.name + " · " + item.package)
                        }
                    }
                }.frame(height:CGFloat(min(rows.count,8))*34)
            }
            if custom {
                Divider()
                Button("使用自定义包名  " + value) { choose(value) }.buttonStyle(.link)
            }
        }.padding(12).frame(width:492).background(p.panel).onAppear { searching = true }
    }
}

struct AnalysisQueryView: View {
    @ObservedObject var m: AnalysisWorkspace
    let p: ThemePalette
    @State private var shelf = 0
    @State private var filter = ""
    @State private var name = ""
    @State private var saving = false
    @State private var clearing = false
    @State private var choosingPackage = false
    private var query: String { m.notebook.draft }
    private var template: String { m.notebook.unfilledSQL ?? query }
    var body: some View {
        HStack(spacing:0) {
            library.frame(width:226).background(p.panel)
            Divider()
            VStack(alignment:.leading,spacing:0) {
                HStack(spacing:9) {
                    Button("新建") { m.edit("") }
                    Button("格式化") { m.notebook.draft = AnalysisSQL.format(query) }.disabled(query.isEmpty)
                    Button("收藏…") { saving = true; name = "" }.disabled(query.isEmpty)
                    Menu("复制") {
                        Button("复制草稿") { m.copy(query) }
                        Button("复制已填参数的 SQL") { perform { m.copy(try m.prepared()) } }
                    }.fixedSize().disabled(query.isEmpty)
                    Spacer()
                    Button("导入 SQL…") { loadSQL() }
                    Button("另存…") { saveSQL() }.disabled(query.isEmpty)
                }.padding(12)
                Divider()
                VStack(alignment:.leading,spacing:8) {
                    HStack {
                        parameter("开始日期","start_ymd")
                        parameter("结束日期","end_ymd")
                        parameter("版本码 · " + m.versionSource,"app_ver_code",placeholder:"全部版本")
                            .help("自动读取项目配置的 versionCode，可能与线上版本不同。可手动修改，清空表示不限。")
                        VStack(alignment:.leading,spacing:3) {
                            Text("是否新用户").font(.caption).foregroundColor(p.muted)
                            Picker("是否新用户",selection:$m.userScope) {
                                ForEach(AnalysisUserScope.allCases,id:\.self) { option in Text(option.title).tag(option) }
                            }.labelsHidden().frame(width:112)
                        }.help(AnalysisUserScope.explanation)
                    }
                    HStack {
                        packageField
                        parameter("国家","country",placeholder:"全部国家").frame(width:110)
                        parameter("渠道","channel",placeholder:"全部渠道").frame(width:128)
                    }
                    HStack {
                        if m.userScope != .all && !query.isEmpty && !template.contains(AnalysisUserScope.placeholder) {
                            if AnalysisUserScope.source(in:template,tables:m.catalog.eventTables) != nil {
                                Text(m.userScope == .new ? "按服务日统计首启及之后的行为" : "按服务日排除当日首启用户")
                                    .font(.caption).foregroundColor(p.muted).help(AnalysisUserScope.explanation)
                            } else {
                                Text("当前 SQL 不跟随新老用户筛选").font(.caption).foregroundColor(p.warning)
                                    .help("请使用事件模板，或在自定义 SQL 中加入 is_new_user = $"+"{is_new_user} 条件。已填入的 SQL 按现有内容运行。")
                            }
                        } else {
                            Text("日期 yyyyMMdd · 仅应用模板中使用的参数").font(.caption).foregroundColor(p.muted)
                        }
                        Spacer()
                        Button("恢复默认") { m.resetParameters() }.controlSize(.small)
                            .help("保留当前包名，恢复最近 7 个完整日、项目版本码、全部用户、国家和渠道")
                        if let original = m.notebook.unfilledSQL {
                            Button("还原模板") { m.edit(original) }.controlSize(.small)
                        }
                        Button("填入编辑器") { perform { try m.fillParameters() } }.controlSize(.small)
                    }
                }.padding(.horizontal,12).padding(.vertical,9).background(p.panel.opacity(0.45))
                Divider()
                if query.isEmpty {
                    HStack {
                        Text("从左侧打开模板，或输入 SELECT 查询。").font(.caption)
                        Button("本地示例") { m.edit(m.input == nil ? "SELECT 1 AS sample" : "SELECT * FROM input LIMIT 100") }.buttonStyle(.link)
                    }.padding(.horizontal,12).padding(.top,9)
                }
                AnalysisEditor(text:$m.notebook.draft,palette:p).frame(minHeight:130)
                Divider()
                HStack {
                    if let input = m.input {
                        Button("input · \(input.rows.count) 行") { m.edit("SELECT * FROM input LIMIT 100") }.help(m.inputName+" · 点击插入本地示例")
                    } else { Button("导入 CSV") { m.pickResult() } }
                    Spacer()
                    Button("本地执行") { m.local() }.disabled(query.isEmpty || m.queryBusy)
                        .help("在本机内存 SQLite 中查询。导入表名为 input。")
                    Button("前往 DataCake") {
                        perform { _ = try m.prepared(); m.section = .cake; if !m.cake.opened { m.cake.start() } }
                    }.buttonStyle(.borderedProminent).disabled(query.isEmpty)
                }.padding(12)
            }
        }
        .alert("收藏 SQL",isPresented:$saving) {
            TextField("名称",text:$name)
            Button("取消",role:.cancel) {}
            Button("保存") {
                m.notebook.favorites.insert(.init(label:name.isEmpty ? "未命名查询" : name,sql:query,engine:"SQL"),at:0)
                shelf = 1
            }
        }
        .alert("清空当前项目的查询历史？",isPresented:$clearing) {
            Button("取消",role:.cancel) {}
            Button("清空",role:.destructive) { m.notebook.history.removeAll() }
        }
    }
    private func perform(_ action:()throws->Void) {
        do { m.problem = ""; try action() } catch { m.problem = error.localizedDescription }
    }
    private var packageField: some View {
        VStack(alignment:.leading,spacing:3) {
            Text("包名").font(.caption).foregroundColor(p.muted)
            Button { choosingPackage.toggle() } label: {
                HStack(spacing:7) {
                    if let item = m.queryProduct {
                        Text(item.name).fontWeight(.medium).lineLimit(1)
                        Text("·").foregroundColor(p.muted)
                    }
                    Text(m.queryPackage.isEmpty ? "选择产品或输入包名" : m.queryPackage)
                        .font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength:1)
                    Image(systemName:"chevron.up.chevron.down").font(.caption).foregroundColor(p.muted)
                }.padding(.horizontal,7).frame(maxWidth:.infinity,minHeight:22)
                    .background(p.field).cornerRadius(5)
                    .overlay(RoundedRectangle(cornerRadius:5).stroke(p.line,lineWidth:1))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
                .help(m.queryPackage.isEmpty ? "选择项目中的产品或输入包名" : m.queryPackage)
                .popover(isPresented:$choosingPackage,arrowEdge:.bottom) {
                    AnalysisPackageChoices(m:m,p:p) { choosingPackage = false }
                }
        }
    }
    private func parameter(_ title:String,_ key:String,placeholder:String = "yyyyMMdd") -> some View {
        VStack(alignment:.leading,spacing:3) {
            Text(title).font(.caption).foregroundColor(p.muted)
            TextField(placeholder,text:Binding(get:{ m.param(key) },set:{ m.setParameter(key,$0) })).textFieldStyle(.roundedBorder)
                .help("模板参数 $"+"{"+key+"}")
        }
    }
    private func loadSQL() {
        let panel = NSOpenPanel()
        guard panel.runModal() == .OK,let url = panel.url else { return }
        perform {
            guard let sql = String(data:try ProjectFiles.read(url,limit:262144),encoding:.utf8) else { throw AnalysisIssue("需要 UTF-8 编码。") }
            m.edit(sql)
        }
    }
    private func saveSQL() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "query.sql"
        if panel.runModal() == .OK, let url = panel.url { perform { try query.write(to:url,atomically:true,encoding:.utf8) } }
    }
    private var library: some View {
        VStack(alignment:.leading,spacing:10) {
            Picker("SQL 记录",selection:$shelf) { Text("模板").tag(0); Text("收藏").tag(1); Text("历史").tag(2) }.labelsHidden().pickerStyle(.segmented)
            TextField("搜索名称或 SQL",text:$filter).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:6) {
                    if shelf == 0 {
                        ForEach(m.catalog.templates.keys.sorted(),id:\.self) { path in
                            let sql = m.catalog.templates[path] ?? ""
                            if filter.isEmpty || (path + sql).localizedCaseInsensitiveContains(filter) {
                                entry((path as NSString).lastPathComponent,(path as NSString).deletingLastPathComponent,sql)
                            }
                        }
                        if m.catalog.templates.isEmpty { Text("在 docs/analytics/ 下保存 .sql 模板。").font(.caption).foregroundColor(p.muted) }
                    } else {
                        let rows = shelf == 1 ? m.notebook.favorites : m.notebook.history
                        if rows.isEmpty { Text(shelf == 1 ? "尚未收藏查询" : "尚无查询历史").font(.caption).foregroundColor(p.muted) }
                        ForEach(rows) { item in
                            if filter.isEmpty || (item.label + item.sql).localizedCaseInsensitiveContains(filter) {
                                entry(item.label,item.engine + " · " + item.date.formatted(date:.numeric,time:.shortened),item.sql)
                                    .contextMenu {
                                        Button("复制") { m.copy(item.sql) }
                                        Button("移除",role:.destructive) {
                                            if shelf == 1 { m.notebook.favorites.removeAll { $0.id == item.id } }
                                            else { m.notebook.history.removeAll { $0.id == item.id } }
                                        }
                                    }
                            }
                        }
                    }
                }
            }
            if shelf == 2 { Button("清空历史…") { clearing = true }.disabled(m.notebook.history.isEmpty) }
            Text("草稿、收藏及最近 80 条 SQL 仅保存在本机，请勿填写凭据。").font(.caption).foregroundColor(p.muted).fixedSize(horizontal:false,vertical:true)
        }.padding(11)
    }
    private func entry(_ title:String,_ subtitle:String,_ sql:String) -> some View {
        Button { m.edit(sql) } label: {
            VStack(alignment:.leading,spacing:5) {
                Text(title).font(.callout.weight(.medium)).lineLimit(2)
                Text(subtitle).lineLimit(2).font(.caption).foregroundColor(p.muted)
                Text(sql.trimmingCharacters(in:.whitespacesAndNewlines).prefix(135)).font(.caption.monospaced()).lineLimit(2).foregroundColor(p.muted)
            }.frame(maxWidth:.infinity,alignment:.leading).padding(8).contentShape(Rectangle())
                .background(query == sql ? p.accent.opacity(0.13) : Color.clear).cornerRadius(7)
        }.buttonStyle(.plain)
    }
}

struct AnalysisCakePanel: View {
    @ObservedObject var m: AnalysisWorkspace
    let p: ThemePalette
    @ObservedObject var cake: AnalysisDataCake
    @State private var confirmed: String?
    @State private var running = false
    @State private var candidates: [AnalysisGrid] = []
    private var draft: String { m.notebook.draft }
    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:8) {
                Button("查询页") { cake.start() }
                Button { cake.web?.goBack() } label: { Image(systemName:"chevron.left") }.help("网页后退")
                Button { cake.web?.reload() } label: { Image(systemName:"arrow.clockwise") }.help("重新载入页面，不自动执行 SQL")
                Divider().frame(height:18)
                Button("SQL 草稿") { m.section = .sql }
                Button("写入网页…") { confirm(run:false) }.disabled(draft.isEmpty || !cake.opened || cake.working)
                Button("执行查询…") { confirm(run:true) }.disabled(draft.isEmpty || !cake.opened || cake.working).buttonStyle(.borderedProminent)
                Spacer()
                Button("读取结果") { read() }.disabled(!cake.opened || cake.working || m.queryBusy)
                    .help("直接读取当前页，无需下载。完整 CSV 可在网页下载，保存后自动导入。")
                Menu {
                    Button("复制已填参数的 SQL") {
                        do { m.copy(try m.prepared()) } catch { m.problem = error.localizedDescription }
                    }
                    Button("从剪贴板导入表格") { m.pasteResult() }
                    Button("导入 CSV / TSV…") { m.pickResult() }
                    Button("在浏览器打开 DataCake") { NSWorkspace.shared.open(AnalysisDataCake.console) }
                    Button("关闭内嵌网页") { cake.close() }
                } label: { Image(systemName:"ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
            }.padding(12)
            HStack {
                Text(cake.location).font(.caption.monospaced()).textSelection(.enabled)
                Text(cake.message).font(.caption).foregroundColor(p.muted).textSelection(.enabled)
                Spacer()
            }.padding(.horizontal,12).padding(.bottom,8)
            Divider()
            if let view = cake.web, cake.opened { AnalysisConsoleView(view:view).id(ObjectIdentifier(view)) }
            else {
                VStack(spacing:14) {
                    Image(systemName:"globe").font(.largeTitle).foregroundColor(p.accent)
                    Text("DataCake 查询").font(.title2.bold())
                    Text("使用平台原有登录和权限。LM 提交前会显示完整 SQL，网页内手动操作由平台管理。")
                        .font(.callout).foregroundColor(p.muted)
                    Button("打开查询页并登录") { cake.start() }.buttonStyle(.borderedProminent)
                    Button("使用外部浏览器") { NSWorkspace.shared.open(AnalysisDataCake.console) }.buttonStyle(.link)
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }.sheet(isPresented:Binding(get:{ confirmed != nil },set:{ if !$0 { confirmed = nil } })) {
            VStack(alignment:.leading,spacing:12) {
                Text(running ? "在 DataCake 执行查询" : "替换网页编辑器内容").font(.title2.bold())
                Text(running ? "将核对网页内容并点击一次运行。请确认账号、引擎与查询范围，执行可能消耗计算资源。" : "将替换当前可见的 SQL 内容，请先保存网页中未保存的草稿。本步不会点击运行。")
                ScrollView { Text(confirmed ?? "").font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading) }
                HStack {
                    Spacer()
                    Button("取消") { confirmed = nil }.keyboardShortcut(.cancelAction)
                    Button(running ? "确认执行" : "写入") { submit() }.buttonStyle(.borderedProminent)
                }
            }.padding(20).frame(width:680,height:440)
        }.sheet(isPresented:Binding(get:{ !candidates.isEmpty },set:{ if !$0 { candidates = [] } })) {
            VStack(alignment:.leading,spacing:12) {
                Text("选择当前页面的结果表").font(.title2.bold())
                Text("仅包含已渲染的行。请先核对查询状态，完整数据可通过平台导出 CSV。")
                List(Array(candidates.enumerated()),id:\.offset) { index, grid in
                    Button {
                        m.present(grid,name:"DataCake · 网页快照",asInput:true); candidates = []
                    } label: {
                        VStack(alignment:.leading) {
                            Text("表 \(index+1) · \(grid.rows.count) 行 · \(grid.columns.count) 列")
                            Text(grid.columns.joined(separator:"  |  ")).lineLimit(3).foregroundColor(p.muted)
                        }.padding(6)
                    }.buttonStyle(.plain)
                }
                Button("取消") { candidates = [] }.keyboardShortcut(.cancelAction)
            }.padding(18).frame(width:560,height:345)
        }
    }
    private func read() {
        let root = m.root
        m.problem = ""
        Task {
            do {
                let grids = try await cake.grids()
                guard root == m.root, m.section == .cake else { return }
                if grids.count == 1, let grid = grids.first {
                    m.present(grid,name:"DataCake · 网页快照",asInput:true)
                } else { candidates = grids }
            } catch { if root == m.root { m.problem = error.localizedDescription } }
        }
    }
    private func confirm(run:Bool) {
        do { m.problem = ""; running = run; confirmed = try m.prepared() } catch { m.problem = error.localizedDescription }
    }
    private func submit() {
        guard let query = confirmed else { return }
        confirmed = nil
        let run = running, scope = m.root
        Task {
            guard scope == m.root else { return }
            do {
                try await cake.apply(query,run:run)
                if run && scope == m.root { m.record("已请求执行 · 请核对页面",sql:query,engine:"DataCake") }
            } catch {
                if scope == m.root { m.problem = error.localizedDescription }
            }
        }
    }
}
