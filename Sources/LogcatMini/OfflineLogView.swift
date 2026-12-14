import SwiftUI
import LogcatCore
import UniformTypeIdentifiers

private struct ArchiveFocusKey: FocusedValueKey { typealias Value = Bool }
extension FocusedValues {
    var archiveFocused: Bool? {
        get { self[ArchiveFocusKey.self] }
        set { self[ArchiveFocusKey.self] = newValue }
    }
}

struct LogFileDrop: ViewModifier {
    let model: LogViewModel
    @Environment(\.openWindow) private var openWindow
    func body(content: Content) -> some View {
        content.dropDestination(for: URL.self) { urls, _ in
            guard urls.count == 1, let url = urls.first, url.isFileURL,
                  ["log","txt"].contains(url.pathExtension.lowercased()), let open = model.openArchive else { return false }
            open(url); openWindow(id: "log-file"); return true
        }
    }
}

@MainActor final class LogArchive: ObservableObject {
    let logs: LogViewModel
    @Published var title = "本地日志"
    @Published var loading = false
    @Published var error: String?
    private var task: Task<Void, Never>?
    private var worker: Task<LogBuffer, Error>?
    init() {
        logs = LogViewModel(defaults: UserDefaults(suiteName: "com.songran.LogcatMini.Offline")!)
        logs.isFile = true
        logs.adbPath = nil
        logs.follow = false
    }
    func choose() {
        let panel = NSOpenPanel()
        panel.title = "打开 UTF-8 日志"
        panel.allowedContentTypes = [UTType(filenameExtension: "log") ?? .plainText, .plainText]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }
    func cancel() {
        task?.cancel(); worker?.cancel(); task = nil; worker = nil; loading = false
    }
    func open(_ url: URL) {
        guard url.isFileURL, ["txt", "log"].contains(url.pathExtension.lowercased()) else {
            error = "请选择本机 .log 或 .txt 文件"; return
        }
        cancel()
        loading = true; error = nil
        let rules = logs.mergeSettings.rules
        let job = Task.detached(priority: .userInitiated) {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            return try SavedLogFile.read(url, rules: rules)
        }
        worker = job
        task = Task { [weak self] in
            let result = await job.result
            guard let self, !Task.isCancelled else { return }
            loading = false; worker = nil; task = nil
            switch result {
            case .success(let value):
                title = url.lastPathComponent
                logs.loadOffline(value, name: title)
            case .failure(let failure):
                error = "无法读取文件。支持 UTF-8，最多 256 MiB、100 万行，单行最多 8 MiB。\(failure.localizedDescription)"
            }
        }
    }
    /// Match the recorded host time, never the device wall clock. Reject gaps after switching or disconnects.
    func show(_ record: CaptureRecord, offset: Double, session: UUID?, android: LogViewModel, ios: LogViewModel) {
        cancel(); error = nil
        logs.clear(); title = "媒体附近日志"
        guard let session, offset.isFinite, offset >= 0,
              let model = [android, ios].first(where: { $0.cachedSessions.contains { $0.id == session && $0.device == record.serial } }),
              let info = model.cachedSessions.first(where: { $0.id == session }), let rows = model.snapshot(session) else {
            error = "该媒体对应的日志缓存已释放，或不属于本次运行。"; return
        }
        let point = record.createdAt.addingTimeInterval(offset)
        loading = true
        task = Task { [weak self] in
            let job = Task.detached(priority: .userInitiated) { () -> (LogBuffer, UInt64)? in
                var nearest: LogEntry?
                var distance = Double.infinity
                var list: [LogEntry] = []
                for row in rows {
                    if Task.isCancelled { return nil }
                    guard let time = row.receivedAt else { continue }
                    let delta = abs(time.timeIntervalSince(point))
                    if delta <= 10 {
                        list.append(row)
                        if delta < distance { nearest = row; distance = delta }
                    }
                }
                guard let nearest else { return nil }
                var buffer = LogBuffer(includesBuiltInRules: false)
                buffer.append(list)
                return (buffer, nearest.id)
            }
            let result = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
            guard let self, !Task.isCancelled else { return }
            loading = false; task = nil
            guard let (buffer, id) = result, model.snapshot(session) != nil else {
                error = "该时刻前后 10 秒内没有保留的日志。"; return
            }
            title = record.deviceName + " · " + (info.package.isEmpty ? "全部应用" : info.package) + " · Mac 接收时间 " +
                point.formatted(date: .omitted, time: .standard) + " ±10 秒"
            logs.loadOffline(buffer, name: title, select: id)
        }
    }
}

struct OfflineLogView: View {
    @ObservedObject var archive: LogArchive
    @ObservedObject var model: LogViewModel
    @ObservedObject var appearance: AppearanceSettings
    @Environment(\.colorScheme) private var scheme
    @State private var height: CGFloat = 230
    private var palette: ThemePalette { appearance.theme.palette(for: scheme) }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Label(archive.title, systemImage: "doc.text").font(.headline).lineLimit(1).truncationMode(.middle)
                Text("只读").font(.caption).foregroundColor(palette.muted)
                Spacer()
                if archive.loading {
                    ProgressView().controlSize(.small)
                    Button("取消", action: archive.cancel)
                }
                Button("打开文件…", action: archive.choose)
                Button("查找") { model.toggleFind() }.help("查找 · ⌘F")
                Menu {
                    LogToolsMenu(model: model)
                    Button("导出筛选日志…", action: model.export).disabled(model.visible.isEmpty || model.exportProgress != nil)
                    Menu("显示列") { LogColumnMenuItems(appearance: appearance) }
                } label: { Image(systemName: "ellipsis.circle") }.fixedSize()
            }.padding(14).background(palette.panel)
            if let error = archive.error ?? model.errorMessage ?? model.filterError {
                HStack {
                    Text(error).foregroundColor(palette.error)
                    Spacer()
                    Button("关闭") { archive.error = nil; model.errorMessage = nil }
                }.padding(10)
            }
            LogFilterControls(model: model, appearance: appearance, palette: palette).padding(12)
            LogStatusStrip(model: model, palette: palette)
            ListSearchHeader(find: model.listFind, palette: palette) { model.activeFindPane = .list }
            if !model.inspectorFullscreen {
                ZStack {
                    LogTable(entries: model.displayed, revision: model.revision, palette: palette, fontSize: appearance.fontSize,
                             visibleColumns: appearance.columns.visibleColumns, filterKey: model.displayKey,
                             follow: $model.follow, selected: $model.selectedLog, find: model.listFind,
                             activate: { model.activeFindPane = .list }, tools: model, showTrace: appearance.showTrace)
                    if model.displayed.isEmpty {
                        Text(model.totalCount == 0 ? "拖入 .log 或 .txt 文件，实时采集会继续" : "没有匹配的记录").foregroundColor(palette.muted)
                    }
                }
            }
            if let entry = model.selectedLog {
                if !model.inspectorFullscreen {
                    InspectorDivider(palette: palette) { height = min(300, max(160, height + $0)) }.frame(height: 9)
                }
                LogInspector(entry: entry, palette: palette, appearance: appearance, fullscreen: $model.inspectorFullscreen,
                             find: model.detailFind, activate: { model.activeFindPane = .detail },
                             copy: { _ = model.copyDetail($0) }, close: { model.selectedLog = nil },
                             simulate: {}, decryptS: {}, tools: model, showFormatted: $model.detailFormatted,
                             canFormat: $model.canFormatDetail)
                    .frame(height: model.inspectorFullscreen ? nil : height)
            }
            HStack {
                Text("\(model.displayed.count) / \(model.totalCount) 条")
                LogErrorControls(model: model, palette: palette)
                Spacer()
                Text(model.notice.isEmpty ? "仅显示文件或快照中已有的记录" : model.notice)
            }.font(.caption).padding(10).background(palette.panel)
        }.foregroundColor(palette.text).background(palette.canvas).tint(palette.accent)
            .focusedSceneValue(\.archiveFocused, true)
            .sheet(item: $model.toolsSheet) { LogSheetView(item: $0, model: model) }
            .dropDestination(for: URL.self) { urls, _ in
                guard urls.count == 1, let url = urls.first else { return false }
                archive.open(url); return true
            }
            .onExitCommand {
                if !model.closeFind() {
                    if model.inspectorFullscreen { model.inspectorFullscreen = false } else { model.endInspection() }
                }
            }
            .onDisappear { archive.cancel(); model.clear(); archive.title = "本地日志" }
    }
}
