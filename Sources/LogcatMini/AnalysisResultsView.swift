import AppKit
import Charts
import SwiftUI
import UniformTypeIdentifiers

struct AnalysisResultsView: View {
    @ObservedObject var m: AnalysisWorkspace
    let p: ThemePalette
    var body: some View {
        VStack(spacing:0) {
            HStack {
                Label(m.grid == nil ? "查询结果" : m.gridName,systemImage:"tablecells")
                    .font(.headline).lineLimit(1).truncationMode(.middle).help(m.gridName)
                if m.grid != nil { Text(m.gridDate,style:.time).foregroundColor(p.muted) }
                Spacer()
                if let url = m.gridURL {
                    Button { m.importFile(url) } label: { Image(systemName:"arrow.clockwise") }.help("从原文件重新载入")
                }
                Button("导入 CSV / TSV…") { m.pickResult() }
                Button("粘贴表格") { m.pasteResult() }
                Button("去写 SQL") { m.section = .sql }
            }.padding(12)
            Divider()
            if let grid = m.grid {
                ResultBrowser(m:m,p:p,grid:grid).id(m.gridDate)
            } else {
                VStack(spacing:12) {
                    Image(systemName:"chart.xyaxis.line").font(.system(size:36)).foregroundColor(p.accent)
                    Text("导入查询结果").font(.title2.bold())
                    Text("从报告打开 CSV、粘贴带表头的数据，或从 DataCake 读取结果。")
                        .foregroundColor(p.muted)
                    Button("打开 DataCake") { m.section = .cake }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
    }
}

private struct ResultBrowser: View {
    @ObservedObject var m: AnalysisWorkspace
    let p: ThemePalette
    let grid: AnalysisGrid
    @State private var filter = ""
    @State private var order: Int?
    @State private var ascending = true
    @State private var rows = [Int]()
    @State private var version = UUID()
    private var plot:Int { m.resultPlot }
    @State private var x = 0
    @State private var y = 0
    @State private var group = -1
    @State private var updating = true
    private var key: String { "\(order ?? -1) \(ascending) \(filter)" }

    var body: some View {
        VStack(spacing:0) {
            HStack {
                TextField("筛选任意列",text:$filter).textFieldStyle(.roundedBorder).frame(maxWidth:250)
                Text("\(rows.count) / \(grid.rows.count) 行 · \(grid.columns.count) 列").foregroundColor(p.muted)
                if updating { ProgressView().controlSize(.small) }
                Spacer()
                Group {
                    Button("复制") { m.copy(grid.csv(indices:rows)) }.help("复制筛选后的表格，含表头")
                    Button("导出 CSV…") { export() }
                    Button("用此表查询") {
                        m.input = grid; m.inputName = m.gridName
                        m.edit("SELECT *\nFROM input\nLIMIT 100")
                    }.help("将完整结果设为本地 input 表，在 SQL 编辑器中继续查询")
                }.disabled(updating)
            }.padding(12)
            if grid.partial {
                Text("仅含网页当前页或截断结果。需要全量时，在 LM 内的 DataCake 下载 CSV，保存后自动导入。")
                    .font(.callout).foregroundColor(p.warning).frame(maxWidth:.infinity,alignment:.leading).padding([.horizontal,.bottom],12)
            }
            HStack {
                Picker("展示",selection:$m.resultPlot) {
                    Text("表格").tag(0); Text("折线").tag(1); Text("柱状").tag(2)
                }.labelsHidden().pickerStyle(.segmented).frame(width:170)
                if plot != 0 {
                    columnPicker("横轴",$x); columnPicker("数值",$y)
                    Picker("分组",selection:$group) {
                        Text("无").tag(-1)
                        ForEach(grid.columns.indices,id:\.self) { i in Text(grid.columns[i]).tag(i) }
                    }.frame(maxWidth:152)
                    Text("前 120 行").font(.caption).foregroundColor(p.muted).help("按表格顺序，跳过非数字")
                } else {
                    Text("点击列名排序，选中行后按 ⌘C 复制").font(.caption).foregroundColor(p.muted)
                }
                Spacer()
            }.padding([.horizontal,.bottom],12)
            if plot != 0 { chart.frame(height:190).padding(.horizontal,16).padding(.bottom,10) }
            Divider()
            GridTable(grid:grid,rows:rows,version:version,order:order,ascending:ascending,sort:{ index in
                ascending = order == index ? !ascending : true; order = index
            },copy:m.copy).frame(maxWidth:.infinity,maxHeight:.infinity)
        }.onAppear {
            x = grid.columns.firstIndex { ["day","date","dt","server_date_ymd","日期","服务日","时间"].contains($0.lowercased()) } ?? 0
            group = grid.columns.indices.first { $0 != x && ["产品","品牌","包名","app_id","product","brand"].contains(grid.columns[$0].lowercased()) } ?? -1
            y = grid.columns.indices.filter { $0 != x && $0 != group }.first { i in
                grid.rows.prefix(30).contains { AnalysisGrid.number($0[i]) != nil }
            } ?? 0
        }.task(id:key) {
            updating = true
            if !filter.isEmpty { try? await Task.sleep(nanoseconds:160_000_000) }
            guard !Task.isCancelled else { return }
            let needle = filter, by = order, asc = ascending, data = grid
            let result = await Task.detached { data.indices(filter:needle,order:by,ascending:asc) }.value
            guard !Task.isCancelled else { return }
            rows = result; version = UUID(); updating = false
        }
    }
    private func columnPicker(_ label:String,_ selection:Binding<Int>) -> some View {
        Picker(label,selection:selection) {
            ForEach(grid.columns.indices,id:\.self) { i in Text(grid.columns[i]).tag(i) }
        }.frame(maxWidth:165)
    }
    private struct Point: Identifiable { let id:Int; let label:String; let value:Double; let series:String }
    @ViewBuilder private var chart: some View {
        let points = rows.prefix(120).enumerated().compactMap { n,i in
            AnalysisGrid.number(grid.rows[i][y]).map { Point(id:n,label:grid.rows[i][x],value:$0,series:group < 0 ? "" : grid.rows[i][group]) }
        }
        if points.isEmpty {
            Text("所选列没有可绘制的数字").foregroundColor(p.muted)
        } else if group >= 0 {
            let series = Dictionary(grouping:points,by:\.series)
            if series.count > 10 {
                Text("分组超过 10 个，请筛选结果或更换分组列。").foregroundColor(p.muted)
            } else if series.values.contains(where:{ Set($0.map(\.label)).count != $0.count }) {
                Text("组内横轴有重复值，请先用 SQL 聚合，或将分组设为无。").foregroundColor(p.muted)
            } else {
                Chart(points) { point in
                    if plot == 1 {
                        LineMark(x:.value(grid.columns[x],point.label),y:.value(grid.columns[y],point.value),series:.value("分组",point.series))
                            .foregroundStyle(by:.value("分组",point.series)).symbol(.circle)
                    } else {
                        BarMark(x:.value(grid.columns[x],point.label),y:.value(grid.columns[y],point.value))
                            .foregroundStyle(by:.value("分组",point.series)).position(by:.value("分组",point.series))
                    }
                }.chartLegend(position:.bottom,alignment:.center)
            }
        } else {
            let ticks = points.enumerated().compactMap { n,point in n % max(1,(points.count+5)/6) == 0 ? point.id : nil }
            Chart(points) { point in
                if plot == 1 {
                    LineMark(x:.value("顺序",point.id),y:.value(grid.columns[y],point.value)).symbol(.circle)
                } else {
                    BarMark(x:.value("顺序",point.id),y:.value(grid.columns[y],point.value))
                }
            }.foregroundStyle(p.accent).chartXAxis {
                AxisMarks(values:ticks) { value in
                    AxisValueLabel {
                        if let i = value.as(Int.self), let point = points.first(where: { $0.id == i }) {
                            Text(point.label).lineLimit(1)
                        }
                    }
                }
            }
        }
    }
    private func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]; panel.nameFieldStringValue = "result.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ("\u{FEFF}" + grid.csv(indices:rows)).write(to:url,atomically:true,encoding:.utf8)
            m.notice = "已导出 \(rows.count) 行到 \(url.lastPathComponent)"
        } catch { m.problem = error.localizedDescription }
    }
}

private struct GridTable: NSViewRepresentable {
    let grid: AnalysisGrid
    let rows: [Int]
    let version: UUID
    let order: Int?
    let ascending: Bool
    let sort: (Int)->Void
    let copy: (String)->Void
    final class Table: NSTableView {
        var onCopy: ()->Void = {}
        @objc func copy(_ sender: Any?) { onCopy() }
        override func performKeyEquivalent(with event:NSEvent) -> Bool {
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command && event.charactersIgnoringModifiers == "c" {
                onCopy(); return true
            }
            return super.performKeyEquivalent(with:event)
        }
    }
    final class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
        var owner: GridTable
        init(_ owner:GridTable) { self.owner = owner }
        func numberOfRows(in tableView:NSTableView) -> Int { owner.rows.count }
        func tableView(_ tableView:NSTableView,didClick tableColumn:NSTableColumn) {
            if let i = Int(tableColumn.identifier.rawValue) { owner.sort(i) }
        }
        func tableView(_ tableView:NSTableView,viewFor tableColumn:NSTableColumn?,row:Int) -> NSView? {
            guard let column = tableColumn, let i = Int(column.identifier.rawValue), owner.rows.indices.contains(row) else { return nil }
            let id = NSUserInterfaceItemIdentifier("resultCell")
            let label = tableView.makeView(withIdentifier:id,owner:nil) as? NSTextField ?? NSTextField(labelWithString:"")
            label.identifier = id; label.lineBreakMode = .byTruncatingTail
            label.font = .monospacedDigitSystemFont(ofSize:12,weight:.regular)
            label.stringValue = owner.grid.rows[owner.rows[row]][i]
            label.toolTip = label.stringValue
            return label
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context:Context) -> NSScrollView {
        let view = NSScrollView(), table = Table(), source = context.coordinator
        view.hasHorizontalScroller = true; view.hasVerticalScroller = true
        table.usesAlternatingRowBackgroundColors = true; table.allowsMultipleSelection = true
        table.rowHeight = 24; table.columnAutoresizingStyle = .noColumnAutoresizing
        table.dataSource = source; table.delegate = source
        table.onCopy = { [weak table,weak source] in
            guard let table, let data = source?.owner, table.numberOfSelectedRows > 0 else { return }
            data.copy(data.grid.csv(indices:table.selectedRowIndexes.compactMap { data.rows.indices.contains($0) ? data.rows[$0] : nil }))
        }
        for (i,title) in grid.columns.enumerated() {
            let column = NSTableColumn(identifier:NSUserInterfaceItemIdentifier(String(i)))
            column.title = title; column.minWidth = 60
            column.width = CGFloat(min(330,max(124,12 * title.count + 24)))
            table.addTableColumn(column)
        }
        view.documentView = table
        return view
    }
    func updateNSView(_ view:NSScrollView, context:Context) {
        guard let table = view.documentView as? Table, context.coordinator.owner.version != version else { return }
        context.coordinator.owner = self
        for column in table.tableColumns {
            guard let i = Int(column.identifier.rawValue) else { continue }
            column.title = grid.columns[i] + (order == i ? (ascending ? " ↑" : " ↓") : "")
        }
        table.deselectAll(nil); table.reloadData()
    }
}
