import SwiftUI
import AppKit

struct AnalysisWorkspaceView: View {
    @ObservedObject var appearance: AppearanceSettings
    let linkedRoot: URL?
    let package: String
    let inspect: (String) -> Void
    @StateObject private var model = AnalysisWorkspace()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.workspaceActive) private var active
    private var palette: ThemePalette { appearance.theme.palette(for: scheme) }
    var body: some View {
        AnalysisPanel(m:model,p:palette,inspect:inspect)
            .onAppear { model.start(linked:linkedRoot,package:package) }
            .onChange(of: active) { visible in if !visible { model.saveNow() } }
            .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in model.saveNow() }
            .task(id:active) {
                guard active else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds:3_000_000_000) } catch { return }
                    if !Task.isCancelled { model.refresh(automatic:true) }
                }
            }
    }
}

struct AnalysisPanel: View {
    @ObservedObject var m: AnalysisWorkspace
    let p: ThemePalette
    let inspect: (String) -> Void
    var body: some View {
        VStack(spacing:0) {
            toolbar
            Divider()
            HStack(spacing:0) {
                side.frame(width:166).background(p.panel)
                Divider()
                VStack(spacing:0) {
                    if !m.problem.isEmpty || !m.notice.isEmpty {
                        HStack {
                            Image(systemName:m.problem.isEmpty ? "checkmark.circle" : "exclamationmark.triangle")
                            Text(m.problem.isEmpty ? m.notice : m.problem).textSelection(.enabled).lineLimit(3)
                            Spacer()
                            Button { m.problem = ""; m.notice = "" } label: { Image(systemName:"xmark") }.buttonStyle(.plain)
                        }.font(.callout).foregroundColor(m.problem.isEmpty ? p.accent : p.warning).padding(9).background(p.chip)
                    }
                    content.frame(maxWidth:.infinity,maxHeight:.infinity)
                }
            }
        }.foregroundColor(p.text).background(p.canvas).tint(p.accent)
            .sheet(isPresented:$m.showRequest) {
                VStack(alignment:.leading,spacing:13) {
                    Text("继续用 Codex 分析").font(.title2.bold())
                    Text("核对内容后复制到 Codex。LM 不会自动发送查询或数据。").foregroundColor(p.muted)
                    TextEditor(text:$m.request).font(.body).padding(8).background(p.field).cornerRadius(8)
                    HStack {
                        Button("取消") { m.showRequest = false }.keyboardShortcut(.cancelAction)
                        if m.section == .results, m.grid != nil {
                            Button("保存完整 CSV 并附路径…") { m.attachCSV() }
                        }
                        Spacer()
                        Button("复制分析请求") { m.copy(m.request); m.showRequest = false }.buttonStyle(.borderedProminent)
                    }
                }.padding(20).frame(width:640,height:440)
            }
    }
    private var toolbar: some View {
        HStack(spacing:12) {
            Menu {
                Button("选择项目目录…") { m.pickProject() }
                if let root = m.root { Button("在访达打开当前项目") { NSWorkspace.shared.open(root) } }
                Divider()
                ForEach(m.recent,id:\.self) { path in Button(path) { m.selectProject(URL(fileURLWithPath:path)) } }
            } label: {
                Label(m.root?.lastPathComponent ?? "选择项目",systemImage:"folder")
                    .lineLimit(1).truncationMode(.middle)
            }.frame(maxWidth:203).help(m.root?.path ?? "选择工程根目录")
            Picker("产品",selection:Binding(get:{ m.notebook.brand },set:m.selectBrand)) {
                Text("全部产品").tag("")
                ForEach(m.catalog.products) { brand in Text(brand.name).tag(brand.id) }
            }.labelsHidden().frame(width:142).disabled(m.catalog.products.isEmpty)
            if let brand = m.brand { Text(brand.package).font(.caption.monospaced()).foregroundColor(p.muted).lineLimit(1).textSelection(.enabled) }
            Spacer()
            if m.queryBusy {
                ProgressView().controlSize(.small)
                Button("取消查询") { m.cancelQuery() }
            } else if m.busy { ProgressView().controlSize(.small) }
            Button { m.refresh() } label: { Image(systemName:"arrow.clockwise") }.buttonStyle(.plain).help("重新索引项目资料")
            Button { m.ask() } label: { Label("继续分析",systemImage:"text.bubble") }.disabled(m.root == nil)
        }.padding(.horizontal,16).frame(height:52).background(p.panel)
    }
    private var side: some View {
        VStack(alignment:.leading,spacing:4) {
            ForEach(AnalysisSection.allCases) { item in
                if item == .reports || item == .sql {
                    Text(item == .reports ? "项目资料" : "查询与分析").font(.caption.weight(.medium)).foregroundColor(p.muted)
                        .padding(.horizontal,9).padding(.top,item == .reports ? 4 : 18).padding(.bottom,3)
                }
                Button {
                    m.section = item
                } label: {
                    HStack(spacing:8) {
                        Image(systemName:item.symbol).frame(width:17)
                        Text(item.rawValue).lineLimit(1)
                        Spacer(minLength:1)
                        if item.documents || item == .events {
                            Text(String(m.count(item)))
                                .font(.caption.monospacedDigit()).foregroundColor(p.muted)
                        }
                    }.frame(height:33).padding(.horizontal,9).contentShape(Rectangle())
                        .foregroundColor(m.section == item ? p.accent : p.text)
                        .background(m.section == item ? p.accent.opacity(0.13) : .clear).cornerRadius(7)
                }.buttonStyle(.plain)
            }
            Spacer()
            Button { m.pickResult() } label: { Label("导入 CSV / TSV",systemImage:"square.and.arrow.down") }
                .buttonStyle(.plain).padding(8).disabled(m.root == nil)
            Divider()
            Label(m.busy ? "更新中" : "本地资料自动更新",systemImage:"arrow.triangle.2.circlepath")
                .font(.caption).foregroundColor(p.muted).padding(.horizontal,8).padding(.vertical,6)
        }.padding(10)
    }
    @ViewBuilder private var content: some View {
        if let root = m.root {
            Group {
                switch m.section {
                case .reports, .tables, .metrics, .reference: AnalysisDocumentsView(m:m,p:p,root:root)
                case .events:
                    GeometryReader { space in
                        AnalysisEventsView(m:m,p:p,root:root,inspect:inspect)
                            .frame(width:space.size.width,height:space.size.height)
                    }
                case .sql: AnalysisQueryView(m:m,p:p)
                case .results: AnalysisResultsView(m:m,p:p)
                case .cake: AnalysisCakePanel(m:m,p:p,cake:m.cake)
                }
            }.id(root.path)
        } else {
            VStack(spacing:14) {
                Image(systemName:"folder.badge.plus").font(.largeTitle).foregroundColor(p.accent)
                Text("选择要分析的项目").font(.title2.bold())
                Text("自动索引 docs/reports 和 docs/analytics，无需连接手机。").foregroundColor(p.muted)
                Button("选择项目目录…") { m.pickProject() }.buttonStyle(.borderedProminent)
            }
        }
    }
}

private struct AnalysisDocumentsView: View {
    @ObservedObject var m: AnalysisWorkspace
    let p: ThemePalette
    let root: URL
    var body: some View {
        HStack(spacing:0) {
            if m.comparison == nil { sidebar.frame(width:238); Divider() }
            if let doc = m.document {
                VStack(spacing:0) {
                    HStack {
                        Button { toggle(doc) } label: { Image(systemName:m.notebook.stars.contains(doc.id) ? "star.fill" : "star") }
                            .buttonStyle(.plain).help("收藏当前文档")
                        if let other = m.comparison {
                            Button("结束对照") { m.comparison = nil }
                            Text((other as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle).font(.caption)
                        } else if m.section == .reports {
                            Menu("对照报告") {
                                ForEach(m.catalog.documents.filter { $0.section == .reports && $0.id != doc.id }) { other in
                                    Button(other.title + "  " + other.period) { m.comparison = other.id }
                                }
                            }.fixedSize()
                        }
                        if let table = m.catalog.sourceTable(for:doc), m.comparison == nil {
                            Button("查看底表") { m.go(table) }.help(table.source)
                        } else if doc.section == .tables && !doc.source.isEmpty {
                            Button("复制表名") { m.copy(doc.source) }.help(doc.source)
                        }
                        if !doc.related.isEmpty {
                            Menu("附件 \(doc.related.count)") {
                                ForEach(doc.related,id:\.self) { path in
                                    Button((path as NSString).lastPathComponent) { m.open(root.appendingPathComponent(path)) }
                                }
                            }.fixedSize()
                        }
                        Spacer()
                        Button("A−") { m.notebook.fontSize = max(11,m.notebook.fontSize-1) }
                        Button("A+") { m.notebook.fontSize = min(26,m.notebook.fontSize+1) }
                        Menu {
                            Button("复制 Markdown") { m.copy(doc.body) }
                            Button("复制文档路径") { m.copy(root.appendingPathComponent(doc.id).path) }
                            Button("在访达显示") { NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent(doc.id)]) }
                        } label: { Image(systemName:"ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                    }.padding(.horizontal,13).frame(height:41).background(p.panel)
                    Divider()
                    HStack(spacing:0) {
                        reader(doc)
                        if let other = m.catalog.documents.first(where:{ $0.id == m.comparison }) {
                            Divider()
                            reader(other)
                        }
                    }
                }
            } else {
                VStack(spacing:12) {
                    Image(systemName:"doc.text.magnifyingglass").font(.largeTitle)
                    Text(m.busy ? "正在读取项目资料…" : "没有匹配的\(m.section.rawValue)").font(.headline)
                    Text(folder).font(.callout.monospaced()).textSelection(.enabled)
                    Button("清除筛选") { m.search = ""; m.topic = ""; m.month = ""; m.onlyFavorites = false; m.selectBrand(""); m.comparison = nil }
                }.frame(maxWidth:.infinity).foregroundColor(p.muted)
            }
        }.onChange(of:m.section) { _ in m.comparison = nil }
    }
    private func toggle(_ doc: AnalysisDocument) {
        if m.notebook.stars.contains(doc.id) { m.notebook.stars.remove(doc.id) } else { m.notebook.stars.insert(doc.id) }
    }
    private var folder: String {
        switch m.section {
        case .reports: return "docs/reports/"
        case .metrics: return "docs/analytics/metrics/"
        case .tables: return "docs/analytics/tables/"
        default: return "docs/analytics/"
        }
    }
    private func reader(_ doc: AnalysisDocument) -> some View {
        AnalysisReader(root:root, doc:doc, p:p, size:m.notebook.fontSize, open:m.open)
            .id(doc.id).frame(minWidth:0,maxWidth:.infinity,maxHeight:.infinity)
    }
    private var sidebar: some View {
        let base = m.baseDocuments, items = m.documents
        let topics = Set(base.map(\.topic).filter { !$0.isEmpty }).sorted()
        let months = Set(base.map { String($0.date.filter(\.isNumber).prefix(6)) }.filter { $0.count == 6 }).sorted(by:>)
        return VStack(alignment:.leading,spacing:9) {
            HStack {
                Text(m.section.rawValue).font(.headline)
                Text("\(items.count)").font(.caption).foregroundColor(p.muted)
                Spacer()
                Button { m.onlyFavorites.toggle() } label: { Image(systemName:m.onlyFavorites ? "star.fill" : "star") }
                    .buttonStyle(.plain).help("仅看收藏")
            }
            TextField("搜索标题、正文、路径",text:$m.search).textFieldStyle(.roundedBorder)
            if !topics.isEmpty || !months.isEmpty {
                HStack {
                    if !months.isEmpty {
                        Picker("月份",selection:$m.month) {
                            Text("全部月份").tag("")
                            ForEach(months,id:\.self) { Text($0).tag($0) }
                        }.labelsHidden()
                    }
                    if !topics.isEmpty {
                        Picker("主题",selection:$m.topic) {
                            Text("全部主题").tag("")
                            ForEach(topics,id:\.self) { Text($0).tag($0) }
                        }.labelsHidden()
                    }
                }.controlSize(.small)
            }
            Divider()
            ScrollView {
                LazyVStack(alignment:.leading,spacing:5) {
                    ForEach(items) { doc in
                        Button { m.selectedID = doc.id } label: {
                            VStack(alignment:.leading,spacing:4) {
                                Text((m.notebook.stars.contains(doc.id) ? "★ " : "") + doc.title).lineLimit(3).font(.system(size:13,weight:.medium))
                                let caption = [doc.period,doc.source,doc.topic].filter { !$0.isEmpty }.joined(separator:" · ")
                                Text(caption.isEmpty ? (doc.id as NSString).lastPathComponent : caption).font(.caption)
                                    .foregroundColor(p.muted).lineLimit(2)
                            }.frame(maxWidth:.infinity,alignment:.leading).padding(9).contentShape(Rectangle())
                                .background((m.selectedID ?? items.first?.id) == doc.id || (items.first?.id == doc.id && !items.contains { $0.id == m.selectedID }) ? p.accent.opacity(0.12) : Color.clear)
                                .cornerRadius(7)
                        }.buttonStyle(.plain).help(doc.id)
                    }
                }
            }
        }.padding(12).background(p.panel.opacity(0.45))
    }
}

private struct AnalysisReader: View {
    let root: URL
    let doc: AnalysisDocument
    let p: ThemePalette
    let size: Int
    let open: (URL)->Void
    @State private var anchor: Int?
    @State private var find = ""
    @State private var findID = 0
    private var headings: [String] {
        var fenced = false
        return doc.body.components(separatedBy:.newlines).compactMap { line in
            if line.hasPrefix("~~~") || line.hasPrefix(String(repeating:"\u{60}",count:3)) { fenced.toggle(); return nil }
            guard !fenced, line.first == "#", let space = line.firstIndex(of:" ") else { return nil }
            return String(line[line.index(after:space)...])
        }
    }
    var body: some View {
        VStack(spacing:0) {
            HStack {
                Menu("目录") {
                    ForEach(Array(headings.enumerated()),id:\.offset) { i,title in
                        Button(title) { anchor = nil; DispatchQueue.main.async { anchor = i } }
                    }
                }.fixedSize()
                TextField("页内查找",text:$find).textFieldStyle(.roundedBorder).onSubmit { findID += 1 }
                    .onChange(of: find) { text in if text.isEmpty { findID += 1 } }
                Button { findID += 1 } label: { Image(systemName:"chevron.down") }.disabled(find.isEmpty).help("下一处")
            }.padding(.horizontal,12).frame(height:38)
            Divider()
            AnalysisMarkdown(root:root,file:root.appendingPathComponent(doc.id),content:doc.body,dark:p.dark,size:size,anchor:anchor,find:find,findID:findID,open:open)
            Divider()
            Text(doc.id).font(.caption).foregroundColor(p.muted).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,12).frame(height:26).help(doc.id)
        }
    }
}

private struct AnalysisEventsView: View {
    @ObservedObject var m: AnalysisWorkspace
    let p: ThemePalette
    let root: URL
    let inspect: (String)->Void
    var body: some View {
        let rows = m.events
        let types = Set(m.catalog.events.flatMap { [$0.type,$0.module] }).sorted()
        let activeID = rows.first(where: { $0.id == m.eventID })?.id ?? rows.first?.id
        return HStack(spacing:0) {
            VStack(alignment:.leading,spacing:10) {
                TextField("事件、字段、触发时机",text:$m.search).textFieldStyle(.roundedBorder)
                Picker("筛选",selection:$m.eventType) {
                    Text("全部模块和类型 · \(rows.count)").tag("")
                    ForEach(types,id:\.self) { Text($0).tag($0) }
                }.labelsHidden()
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:3) {
                        ForEach(rows) { e in
                            Button { m.eventID = e.id } label: {
                                VStack(alignment:.leading,spacing:4) {
                                    Text(e.name).font(.callout.monospaced()).lineLimit(2)
                                    Text(e.module + " · " + e.type).font(.caption).foregroundColor(p.muted)
                                }.frame(maxWidth:.infinity,alignment:.leading).padding(8).contentShape(Rectangle())
                                    .background(activeID == e.id ? p.accent.opacity(0.12) : .clear).cornerRadius(6)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }.padding(12).frame(width:265).background(p.panel)
            Divider()
            if let e = m.event {
                ScrollView {
                    VStack(alignment:.leading,spacing:15) {
                        Text(e.module + "  /  " + e.type).font(.callout).foregroundColor(p.muted)
                        Text(e.name).font(.title2.monospaced().bold()).textSelection(.enabled)
                        HStack {
                            Button("复制事件名") { m.copy(e.name) }
                            Button("生成 SQL") { m.eventQuery(e) }.buttonStyle(.borderedProminent)
                            Button("查看当前日志") { inspect(e.name) }
                        }
                        Divider()
                        field("触发时机",e.trigger)
                        field("适用产品",e.products.map { id in m.catalog.products.first { $0.id == id }?.name ?? id }.joined(separator:"、"))
                        if !e.parameters.isEmpty {
                            HStack {
                                Text("参数 · \(e.parameters.count)").font(.headline)
                                Button("复制") { m.copy(e.parameters.joined(separator:", ")) }.buttonStyle(.link)
                            }
                            LazyVGrid(columns:[GridItem(.adaptive(minimum:172),alignment:.leading)],alignment:.leading,spacing:7) {
                                ForEach(Array(e.parameters.enumerated()),id:\.offset) { _,field in
                                    Button { m.copy(field) } label: {
                                        Text(field).font(.caption.monospaced()).padding(6).background(p.chip).cornerRadius(5)
                                    }.buttonStyle(.plain).help("复制 " + field)
                                }
                            }
                        }
                        field("说明",e.notes)
                        field("源码位置",e.sources.joined(separator:"\n"))
                        if !e.screenshot.isEmpty {
                            let local = root.appendingPathComponent(e.screenshot)
                            if ProjectFiles.inside(local,root:root), let bytes = try? ProjectFiles.read(local,limit:12_582_912), let image = NSImage(data:bytes) {
                                Image(nsImage:image).resizable().scaledToFit().frame(maxHeight:390)
                            } else { field("截图索引",e.screenshot) }
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(22)
                }.id(e.id)
            } else { Text("没有匹配事件，请检查产品、筛选条件及 docs/analytics/。").foregroundColor(p.muted).frame(maxWidth:.infinity) }
        }
    }
    @ViewBuilder private func field(_ title:String,_ value:String) -> some View {
        if !value.isEmpty {
            VStack(alignment:.leading,spacing:5) {
                Text(title).font(.headline)
                Text(value).textSelection(.enabled).foregroundColor(p.muted).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
}
