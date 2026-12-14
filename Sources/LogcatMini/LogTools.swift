import SwiftUI
import AppKit
import LogcatCore

struct LogActionStyle: ButtonStyle {
    let palette: ThemePalette
    var primary = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 10).frame(height: 29)
            .foregroundColor(primary ? palette.onAccent : palette.text)
            .background(primary ? palette.accent : palette.field, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(primary ? .clear : palette.line))
            .opacity(enabled ? (configuration.isPressed ? 0.68 : 1) : 0.48)
    }
}

struct LogToolLabelStyle: LabelStyle {
    let compact: Bool
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon
            if !compact { configuration.title.fixedSize() }
        }
    }
}

struct JSONPair: Identifiable {
    let id = UUID()
    let first: String
    let second: String
    let title: String
}

enum LogSheet: Identifiable {
    case compare(JSONPair), mask(LogExport), groups([LogEntry]), cache, alias(String, String)
    var id: String {
        switch self {
        case .compare: return "compare"
        case .mask: return "mask"
        case .groups: return "groups"
        case .cache: return "cache"
        case .alias: return "alias"
        }
    }
}

struct LogToolsMenu: View {
    @ObservedObject var model: LogViewModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        if !model.isFile {
            Button("从现在开始") { model.mark(nil) }.disabled(model.paused)
            if !model.sessionMarks.isEmpty {
                Menu("从安装记录开始") {
                    ForEach(model.sessionMarks) { mark in
                        Button(mark.date.formatted(date: .abbreviated, time: .standard) + " · " + mark.info) {
                            model.mark(id: mark.firstID)
                        }
                    }
                }
            }
            Button("本地日志窗口…") { openWindow(id: "log-file") }
        }
        Button("崩溃与错误分组…") { model.toolsSheet = .groups(model.sourceRows) }.disabled(model.errorCount == 0)
        Button("脱敏复制或导出当前列表…") { model.toolsSheet = .mask(model.plan(model.displayed, masked: true)) }
            .disabled(model.displayed.isEmpty)
        if !model.isFile { Button("管理会话缓存…") { model.toolsSheet = .cache } }
        Divider()
    }
}

struct LogStatusStrip: View {
    @ObservedObject var model: LogViewModel
    let palette: ThemePalette
    var body: some View {
        if model.inspection != nil || model.newMark != nil || !model.scope.empty || model.selectionInterval != nil || model.analyzing || model.exportProgress != nil {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    if let view = model.inspection {
                        Button { model.endInspection() } label: { Label("返回筛选", systemImage: "arrow.uturn.backward") }.help("返回原来的筛选与阅读位置 · Esc")
                        Text(view.title).lineLimit(1).truncationMode(.middle).frame(maxWidth: 260)
                            .help(view.reference == nil ? view.title : view.title + " · 同一 ID 可能复用，可用起点缩小范围")
                        if let entry = view.anchor, view.rows.count < model.sourceRows.count {
                            Button("再看 20 条") { model.showContext(entry, radius: view.radius + 20) }
                        }
                        Button("导出片段…") { model.save(model.plan(view.rows)) }.disabled(model.exportProgress != nil)
                    }
                    if model.inspection == nil {
                        if let mark = model.newMark {
                            Button { model.mark(id: mark.firstID) } label: {
                                Label("安装 " + mark.date.formatted(date: .omitted, time: .standard) + " · " + mark.info, systemImage: "flag.fill")
                                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 360)
                            }.help(mark.info + " · 点击只看安装后的日志")
                            Button(action: model.dismissMark) { Image(systemName: "xmark") }.help("收起安装标记")
                        }
                        if model.scope.firstID != nil {
                            Button { model.unmark() } label: { Label("显示此前日志", systemImage: "clock.arrow.circlepath") }
                            if let first = model.visible.first, let start = model.scope.firstID, first.id < start {
                                Text("首行包含标记前的分段")
                            }
                        }
                        if let tag = model.scope.onlyTag {
                            Button { model.only(nil) } label: { Label("Tag = \(tag)", systemImage: "xmark.circle") }
                        }
                        ForEach(model.scope.excluded.sorted(), id: \.self) { tag in
                            Button { model.include(tag) } label: { Label("排除 \(tag)", systemImage: "xmark.circle") }
                        }
                        if !model.scope.empty {
                            Text("\(model.visible.count) / \(model.totalCount) 条").monospacedDigit().foregroundColor(palette.muted)
                        }
                    }
                    if let interval = model.selectionInterval { Label("间隔 \(interval)", systemImage: "timer").monospacedDigit() }
                    if model.analyzing { Button("取消追踪", action: model.cancelAnalysis) }
                    if let progress = model.exportProgress {
                        ProgressView(value: progress).frame(width: 90)
                        Button("取消导出 \(Int(progress * 100))%", action: model.cancelExport)
                    }
                }.buttonStyle(.borderless).font(.system(size: 12, weight: .medium)).foregroundColor(palette.accent)
                    .padding(.horizontal, 16).padding(.vertical, 7)
            }.fixedSize(horizontal: false, vertical: true).background(palette.panel)
        }
    }
}

// Keep transient ingestion progress in the existing footer so queue changes
// never insert or remove a row above the log table.
struct LogBacklogStatus: View {
    @ObservedObject var model: LogViewModel
    let palette: ThemePalette
    var body: some View {
        if model.backlog > 0 {
            Text("\(model.backlog.formatted()) 条待处理")
                .monospacedDigit()
                .lineLimit(1)
                .foregroundColor(palette.warning)
        }
    }
}

struct LogErrorControls: View {
    @ObservedObject var model: LogViewModel
    let palette: ThemePalette
    var body: some View {
        if model.errorCount > 0 {
            HStack(spacing: 6) {
                Button { model.moveError(-1) } label: { Image(systemName: "chevron.up") }.help("上一条错误")
                Button("\(model.matchingErrors.count)/\(model.errorCount) 错误") { model.moveError(1) }
                    .help("当前列表 / 会话错误总数 · 点击跳到下一条错误")
                Button { model.moveError(1) } label: { Image(systemName: "chevron.down") }.help("下一条错误")
            }.fixedSize().foregroundColor(palette.error).buttonStyle(.plain)
        }
    }
}

struct LogSheetView: View {
    let item: LogSheet
    @ObservedObject var model: LogViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var alias = ""
    @State private var release: CachedSession?
    @State private var groups: [LogAnalysis.ErrorGroup]?
    @State private var preview: String?
    @State private var copied = false
    @State private var copying = false
    @State private var copyOverflow = false
    var body: some View {
        switch item {
        case .compare(let pair): JSONComparisonView(pair: pair)
        case .alias(let serial, let original):
            VStack(alignment: .leading, spacing: 16) {
                Text("设备别名").font(.title3.bold())
                Text(original + " · " + serial).textSelection(.enabled).foregroundStyle(.secondary)
                TextField("留空恢复原名", text: $alias)
                HStack {
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("保存") { model.setAlias(alias, serial: serial); dismiss() }.keyboardShortcut(.defaultAction)
                }
            }.padding(22).frame(width: 410).onAppear { alias = model.aliases[serial] ?? "" }
        default:
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(caption).font(.title3.bold())
                    Spacer()
                    Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                switch item {
                case .mask(let plan): maskView(plan)
                case .groups(let rows): groupList(rows)
                case .cache: cacheList
                default: EmptyView()
                }
            }.padding(20).frame(width: 720, height: 490)
        }
    }
    private var caption: String {
        switch item {
        case .mask: return "脱敏预览"
        case .cache: return "会话缓存"
        default: return "崩溃与错误分组"
        }
    }
    private var cacheList: some View {
        VStack(alignment: .leading) {
            Text("按原文和记录结构估算，未计入索引、界面和临时副本。释放后无法恢复。").font(.callout).foregroundStyle(.secondary)
            List(model.cachedSessions) { session in
                HStack {
                    VStack(alignment: .leading) {
                        Text((session.id == model.sessionID ? "当前 · " : "") + (session.package.isEmpty ? "全部应用" : session.package))
                        Text(session.device + (session.user == 0 ? "" : " · 用户 \(session.user)") + " · \(session.count) 条 · 约 " + ByteCountFormatter.string(fromByteCount: Int64(session.bytes), countStyle: .memory))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("导出") {
                        if let rows = model.snapshot(session.id) {
                            model.save(LogExport(entries: rows, device: session.device, package: session.package))
                        }
                    }.disabled(model.exportProgress != nil || session.count == 0)
                    Button("释放", role: .destructive) { release = session }.disabled(model.exportProgress != nil)
                }.padding(.vertical, 5)
            }
            if let progress = model.exportProgress {
                HStack { ProgressView(value: progress); Button("取消导出", action: model.cancelExport) }
            }
        }.alert("释放此会话的全部缓存？", isPresented: Binding(get: { release != nil }, set: { if !$0 { release = nil } }), presenting: release) { session in
            Button("取消", role: .cancel) {}
            Button("释放", role: .destructive) { model.releaseCache(session.id) }
        } message: { session in Text("\(session.device) · \(session.package) 的内存日志将清空，包含确认前新收到的记录。已导出的文件保留。") }
    }
    private func groupList(_ rows: [LogEntry]) -> some View {
        VStack(alignment: .leading) {
            Text("按当前会话快照中的异常类型和栈帧或相同错误文本归组。点击时间查看附近记录。").foregroundStyle(.secondary)
            if let groups {
                if groups.isEmpty { Text("快照内没有错误"); Spacer() }
                List(groups) { group in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(group.count) 次 · \(group.first.tag)  \(group.title)").lineLimit(2)
                            if let frame = group.frame { Text(frame).font(.caption.monospaced()).lineLimit(2) }
                        }
                        Spacer()
                        Button("首次 " + group.first.time) { dismiss(); model.showContext(group.first) }
                        Button("最后 " + group.last.time) { dismiss(); model.showContext(group.last) }
                    }.padding(.vertical, 5)
                }
            } else { ProgressView(); Spacer() }
        }.task {
            let worker = Task.detached { LogAnalysis.groups(rows) }
            groups = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        }
    }
    private func maskView(_ plan: LogExport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("预览前 100 条，最多 64 KiB。自动遮盖常见凭据和设备标识，可能有遗漏，请核对后再分享。")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                Text(preview ?? "正在处理…").font(.system(size: 12, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            HStack {
                if copyOverflow { Text("内容超过 16 MiB，请导出文件。").font(.caption) }
                Button(copying ? "正在处理…" : copied ? "已复制" : "复制全部 \(plan.entries.count) 条") {
                    copying = true
                    Task {
                        let text = await Task.detached { () -> String? in
                            var output = ""
                            for row in plan.entries {
                                if !output.isEmpty { output += "\n" }
                                output += plan.render(row)
                                if output.utf8.count > 16 * 1024 * 1024 { return nil }
                            }
                            return output
                        }.value
                        copying = false
                        if let text { copied = model.copyDetail(text) } else { copyOverflow = true }
                    }
                }.disabled(copyOverflow || copying || preview == nil || plan.entries.count > 10000).help("超过 1 万条请使用文件导出")
                Spacer()
                Button("导出全部 \(plan.entries.count) 条…") { model.save(plan); if model.exportProgress != nil { dismiss() } }
                    .disabled(preview == nil || model.exportProgress != nil)
            }
        }.task {
            preview = await Task.detached {
                var result = plan.header
                for entry in plan.entries.prefix(100) {
                    result += "\n" + plan.render(entry)
                    if result.utf8.count > 65536 { return String(decoding: result.utf8.prefix(65536), as: UTF8.self) + "…" }
                }
                return result
            }.value
        }
    }
}

struct JSONComparisonView: View {
    let pair: JSONPair
    @Environment(\.dismiss) private var dismiss
    @State private var ignoreTime = false
    @State private var loading = true
    @State private var changes: [LogJSONComparison.Difference]?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("JSON 字段对比").font(.title3.bold())
                Spacer()
                Toggle("忽略 time、ts、timestamp", isOn: $ignoreTime)
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(pair.title).foregroundStyle(.secondary).lineLimit(2)
            if loading { ProgressView(); Spacer() }
            else if let changes {
                Text("\(changes.count) 处差异 · 按片段和数组下标对齐，同名字段按出现顺序比较")
                List(changes) { change in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(change.path).foregroundStyle(.secondary)
                        if let from = change.before { Text("− " + from).foregroundColor(.red) }
                        if let to = change.after { Text("+ " + to).foregroundColor(.green) }
                    }.font(.system(size: 12, design: .monospaced)).textSelection(.enabled).padding(.vertical, 4)
                }
            } else { Text("需要两份完整、未截断且在预览范围内的 JSON 对象或数组。"); Spacer() }
        }.padding(20).frame(width: 760, height: 500)
            .task(id: ignoreTime) {
                loading = true
                let ignore = ignoreTime
                let worker = Task.detached { LogJSONComparison.compare(pair.first, pair.second, ignoreTime: ignore) }
                let value = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
                guard !Task.isCancelled else { return }
                changes = value; loading = false
            }
    }
}

struct LogDiagnostics: View {
    @ObservedObject var model: LogViewModel
    var body: some View {
        Text(model.diagnostics).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        if !model.sourceRows.isEmpty, !model.filtering {
            Button("临时查看未筛选日志", action: model.showAll)
        }
    }
}
