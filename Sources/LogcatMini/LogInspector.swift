import SwiftUI
import AppKit
import LogcatCore

/// Native cursor and dragging keep the divider usable even when the pointer leaves its narrow hit area.
struct InspectorDivider: NSViewRepresentable {
    var palette: ThemePalette
    var onResize: (CGFloat) -> Void
    func makeNSView(context: Context) -> DividerView { DividerView() }
    func updateNSView(_ view: DividerView, context: Context) {
        view.palette = palette; view.onResize = onResize; view.needsDisplay = true
    }
    final class DividerView: NSView {
        var palette: ThemePalette?
        var onResize: ((CGFloat) -> Void)?
        private var previousY: CGFloat = 0
        override init(frame: NSRect) {
            super.init(frame: frame)
            setAccessibilityElement(true); setAccessibilityRole(.splitter)
            setAccessibilityLabel("调整日志详情高度")
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeUpDown) }
        override func mouseDown(with event: NSEvent) { previousY = event.locationInWindow.y }
        override func mouseDragged(with event: NSEvent) {
            let y = event.locationInWindow.y
            onResize?(y - previousY); previousY = y
        }
        override func accessibilityPerformIncrement() -> Bool { onResize?(40); return true }
        override func accessibilityPerformDecrement() -> Bool { onResize?(-40); return true }
        override func draw(_ dirtyRect: NSRect) {
            guard let palette else { return }
            palette.nsPanel.setFill(); bounds.fill()
            palette.nsLine.setFill(); NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
            palette.nsMuted.withAlphaComponent(0.65).setFill()
            NSBezierPath(roundedRect: NSRect(x: bounds.midX - 20, y: bounds.midY - 1.5, width: 40, height: 3), xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
}

struct LogInspector: View {
    let entry: LogEntry
    let palette: ThemePalette
    @ObservedObject var appearance: AppearanceSettings
    @Binding var fullscreen: Bool
    @ObservedObject var find: LogFindState
    let activate: () -> Void
    let copy: (String) -> Void
    let close: () -> Void
    let simulate: () -> Void
    let decryptS: () -> Void
    var tools: LogViewModel? = nil
    @State private var containsS = false
    @State private var formattedDocument: LogFormattedDocument?
    @Binding var showFormatted: Bool
    @Binding var canFormat: Bool
    @State private var expanded = Set<Int>()
    @State private var jsonLayout: LogJSONTextLayout?
    @State private var parsedEntryID: String?
    private var contentID: String { "\(entry.id):\(entry.mergedParts):\(entry.message.hashValue)" }
    private var heading: String {
        var summary = String(entry.displayMessage.prefix(64)).components(separatedBy: .newlines)[0]
        if let range = summary.range(of: #"\s+[a-zA-Z_]+="#, options: .regularExpression) {
            summary = String(summary[..<range.lowerBound])
        }
        return summary.isEmpty ? entry.tag : entry.tag + " · " + summary
    }
    private var currentFormatted: LogFormattedDocument? { parsedEntryID == contentID ? formattedDocument : nil }
    private var currentDocument: LogJSONDocument? { currentFormatted?.json }
    private var visibleText: String { showFormatted ? currentFormatted?.text ?? entry.fullText : entry.fullText }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                Text(heading)
                    .foregroundColor(palette.text).font(.system(size: appearance.uiSize(13), weight: .semibold))
                    .lineLimit(1).help(entry.tag)
                if entry.mergedParts > 1 { Text("已合并 \(entry.mergedParts) 段").foregroundColor(palette.accent) }
                Spacer(minLength: 0)
                Text(entry.time).layoutPriority(1).monospacedDigit().foregroundColor(palette.muted).lineLimit(1)
                Button { activate(); find.open() } label: { Image(systemName: "magnifyingglass") }.help("查找 · ⌘F")
                Button { activate(); showFormatted.toggle() } label: {
                    Image(systemName: "curlybraces").foregroundColor(showFormatted ? palette.accent : palette.muted)
                }.disabled(currentFormatted == nil).help(showFormatted ? "还原格式 · ⌘J" : "格式化日志 · ⌘J")
                Button { copy(visibleText) } label: { Image(systemName: "doc.on.doc") }
                    .keyboardShortcut("c", modifiers: [.command, .option]).help("复制当前格式的完整日志 · ⌥⌘C")
                Menu {
                    Text("PID \(entry.pid) · TID \(entry.tid)")
                    if showFormatted, let document = currentDocument {
                        Button("全部展开") { expanded = document.containerIDs }
                        Button("全部折叠") { expanded = [] }
                    }
                    if let tools {
                        Button("脱敏复制或导出…") { tools.toolsSheet = .mask(tools.plan([entry], masked: true)) }
                        Button("只看此 Tag") { tools.only(entry.tag) }
                        Button("排除此 Tag") { tools.exclude(entry.tag) }
                    }
                    if tools?.isFile != true {
                        Divider()
                        Button("模拟请求", action: simulate)
                        Button("解密 s", action: decryptS).disabled(!containsS)
                    }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("更多详情操作")
                Button { activate(); fullscreen.toggle() } label: {
                    Image(systemName: fullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }.help("详情全屏 · ⌥⌘F")
                Button(action: close) { Image(systemName: "xmark") }.accessibilityLabel("关闭日志详情")
            }.buttonStyle(.plain).font(.system(size: appearance.uiSize(12))).foregroundColor(palette.muted)
            if entry.sourceWasTruncated {
                Text("原始日志含 <…> 截断标记，合并保留现有内容，无法恢复缺失的正文。")
                    .font(.system(size: appearance.uiSize(11))).foregroundColor(palette.warning)
            }
            if find.shown { LogFindBar(find: find, title: "在日志详情中查找", palette: palette, activate: activate) }
            Group {
                if showFormatted, let document = currentDocument {
                    jsonContent(document)
                } else {
                    DetailTextView(text: visibleText, palette: palette, fontSize: appearance.fontSize,
                                   find: find, activate: activate)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(9).background(palette.field, in: RoundedRectangle(cornerRadius: 7))
            if let tools {
                ViewThatFits(in: .horizontal) {
                    inspectionActions(tools, compact: false)
                    inspectionActions(tools, compact: true)
                }
            }
        }
        .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 12)
        .background(palette.panel)
        .simultaneousGesture(TapGesture().onEnded { activate() })
        .onChange(of: find.query) { _ in refreshSearch() }
        .onChange(of: showFormatted) { _ in refreshSearch() }
        .onChange(of: appearance.formatDetailByDefault) { enabled in
            showFormatted = enabled && currentFormatted != nil
        }
        .onChange(of: expanded) { _ in jsonLayout = currentDocument?.textLayout(expanded: expanded) }
        .task(id: contentID) {
            formattedDocument = nil; parsedEntryID = nil; jsonLayout = nil; canFormat = false; showFormatted = false; expanded = []; containsS = false
            refreshSearch()
            let message = entry.displayMessage, id = contentID
            let (result, hasS) = await Task.detached(priority: .userInitiated) {
                (LogFormattedDocument.parse(message), !LogSExtractor.values(in: message).isEmpty)
            }.value
            guard !Task.isCancelled else { return }
            formattedDocument = result; parsedEntryID = id; canFormat = result != nil; containsS = hasS
            expanded = Set(result?.json?.fragments.map { $0.root.id } ?? [])
            jsonLayout = result?.json?.textLayout(expanded: expanded)
            showFormatted = appearance.formatDetailByDefault && result != nil
            refreshSearch()
        }
    }
    private func inspectionActions(_ tools: LogViewModel, compact: Bool) -> some View {
        HStack(spacing: 9) {
            Button { tools.showContext(entry) } label: { Label("查看前后文", systemImage: "rectangle.split.1x2") }
                .buttonStyle(LogActionStyle(palette: palette, primary: true))
            Button { tools.showTrace(entry) } label: { Label("只看同一请求", systemImage: "point.3.connected.trianglepath.dotted") }
                .disabled(LogAnalysis.trace(entry) == nil)
                .help("按完整 trace_id 查看同一会话里匹配的记录")
            Spacer(minLength: 0)
            Button { tools.mark(entry) } label: { Label("从这里开始", systemImage: "flag") }
        }.buttonStyle(LogActionStyle(palette: palette)).labelStyle(LogToolLabelStyle(compact: compact))
    }
    private func refreshSearch() {
        if showFormatted, let document = currentDocument {
            var matches: [String] = []
            let hits = LogSearch.jsonHits(in: document, query: find.query)
            for fragment in document.fragments {
                if !LogSearch.ranges(in: fragment.prefix, query: find.query).isEmpty { matches.append("prefix:\(fragment.id)") }
                let ids = Set(LogJSONTreeRow.visible(root: fragment.root, expanded: document.containerIDs).map { $0.node.id })
                matches += hits.filter { ids.contains($0.nodeID) }.map { "node:\($0.nodeID)" }
            }
            if !LogSearch.ranges(in: document.suffix, query: find.query).isEmpty { matches.append("suffix") }
            find.replaceMatches(matches)
        } else {
            find.replaceMatches(LogSearch.ranges(in: visibleText, query: find.query).map { String($0.location) })
        }
    }
    private func jsonContent(_ document: LogJSONDocument) -> some View {
        return DetailTextView(text: jsonLayout?.text ?? "", palette: palette, fontSize: appearance.fontSize,
                              find: find, activate: activate, jsonLayout: jsonLayout, toggleNode: { id in
            if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
        })
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: find.navigation) { _ in revealJSONMatch(document) }
        .onAppear { revealJSONMatch(document) }
    }
    private func revealJSONMatch(_ document: LogJSONDocument) {
        guard let target = find.current,
              let hit = LogSearch.jsonHits(in: document, query: find.query).first(where: { "node:\($0.nodeID)" == target }) else { return }
        expanded.formUnion(hit.ancestors)
    }
}
