import AppKit
import SwiftUI
import LogcatCore

struct ProjectCheckView: View {
    @ObservedObject var model: LogViewModel
    @ObservedObject var appearance: AppearanceSettings
    let activateAndroid: () -> Void
    @State private var buildSession = UUID()
    @State private var choosingApp = false
    @State private var automation = false
    @StateObject private var qa = QAWorkspace()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openWindow) private var openWindow

    private var target: ProjectTarget? {
        guard let path = model.adbPath, let device = model.device, device.ready,
              let package = model.package, !model.loadingApps else { return nil }
        return ProjectTarget(adb: path, serial: device.id, package: package)
    }

    var body: some View {
        let palette = appearance.theme.palette(for: scheme)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("验证方式", selection: $automation) {
                    Text("手机调试").tag(false)
                    Text("自动回归").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Divider().frame(height: 16)
                Menu {
                    ForEach(model.devices) { device in
                        Button("\(device.name) · \(device.id)") { Task { await model.selectDevice(device.id) } }
                            .disabled(!device.ready)
                    }
                    Divider()
                    Button("刷新设备") { Task { await model.refreshDevices() } }
                } label: {
                    Label(model.device?.name ?? "选择手机", systemImage: "iphone")
                }.fixedSize()
                if let target {
                    Text("用户 " + target.user).foregroundColor(palette.muted)
                    Divider().frame(height: 16)
                    Text(target.packageID).font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button("切换应用") { choosingApp = true }
                    .buttonStyle(LogActionStyle(palette: palette)).disabled(model.device?.ready != true)
                    .popover(isPresented: $choosingApp) {
                        CheckAppPicker(model: model, palette: palette, isPresented: $choosingApp)
                    }
                Button { Task { await model.refreshPackages() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("重新读取手机上的应用和用户")
                    .disabled(model.device?.ready != true || model.loadingApps)
            }.padding(14).background(palette.panel)
            Divider()
            if automation {
                QAWorkspaceView(qa: qa, palette: palette, target: target,
                                build: model.builds.project(for: qa.product?.package ?? ""))
            } else if let target {
                CheckWorkspace(bridge: ProjectBridge(target: target), palette: palette, model: model) { code in
                    guard self.target == target else { return }
                    activateAndroid()
                    model.showProjectLogs(taskCode: code)
                    openWindow(id: "main")
                }.id(target).id(buildSession)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "checklist").font(.largeTitle).foregroundColor(palette.accent)
                    Text(model.loadingApps ? "正在读取应用列表…" : "请在上方选择手机和已安装的 Android 应用")
                    Text("手机调试需要已接入的 Debug 包。").foregroundColor(palette.muted)
                    Button("无需手机，运行本地回归或查看报告") { automation = true }.buttonStyle(.link)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.foregroundColor(palette.text).background(palette.canvas).tint(palette.accent)
            .onReceive(model.builds.$stage.dropFirst()) { stage in
                if stage == .succeeded, let target, target.serial == model.builds.activeTarget?.serial,
                   target.packageID == model.builds.activePackage { buildSession = UUID() }
            }
    }
}

private struct CheckAppPicker: View {
    @ObservedObject var model: LogViewModel
    let palette: ThemePalette
    @Binding var isPresented: Bool
    @State private var search = ""
    @FocusState private var focused: Bool

    private var choices: [AndroidPackage] {
        let pinned = Set(model.favorites.packageIDs + model.builds.projects.map(\.packageID))
        let matching = model.packages.filter {
            search.isEmpty || $0.id.localizedCaseInsensitiveContains(search) ||
                model.favoriteMetadata[$0.id]?.label.localizedCaseInsensitiveContains(search) == true
        }
        return matching.filter { pinned.contains($0.id) } + matching.filter { !pinned.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("搜索包名或应用名称", text: $search).textFieldStyle(.roundedBorder).focused($focused)
            Text("切换后主窗口会同步显示该应用的日志").font(.caption).foregroundColor(palette.muted)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if choices.isEmpty { Text("没有匹配的已安装应用").foregroundColor(palette.muted) }
                    ForEach(choices) { app in
                        Button {
                            isPresented = false
                            model.selectPackage(app.id)
                        } label: {
                            HStack {
                                Image(systemName: app.id == model.selectedPackage ? "checkmark.circle.fill" :
                                        model.favorites.contains(app.id) ? "star.fill" : "app")
                                    .foregroundColor(app.id == model.selectedPackage ? palette.accent : palette.muted)
                                VStack(alignment: .leading) {
                                    if let label = model.favoriteMetadata[app.id]?.label { Text(label).fontWeight(.medium) }
                                    Text(app.id).lineLimit(1).truncationMode(.middle).font(.callout)
                                }
                                Spacer()
                            }.padding(6).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
        }.padding(14).frame(width: 370, height: 350).background(palette.panel).foregroundColor(palette.text)
            .onAppear { focused = true }
    }
}

struct BeylaIDField: View {
    let snapshot: ProjectSnapshot
    let palette: ThemePalette
    @State private var copied: Bool?

    // Older Debug builds supply only a masked account label. Never copy that as an ID.
    static func fullID(_ snapshot: ProjectSnapshot) -> String? {
        guard let value = snapshot.beylaID, !value.isEmpty, !value.contains("•"), value != "未就绪",
              !value.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        return value
    }

    @MainActor static func copy(_ snapshot: ProjectSnapshot, to board: NSPasteboard) -> Bool {
        guard let value = fullID(snapshot) else { return false }
        board.clearContents()
        return board.setString(value, forType: .string)
    }

    var body: some View {
        let value = Self.fullID(snapshot)
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Beyla ID").foregroundColor(palette.muted)
                Spacer()
                if value != nil {
                    Button {
                        copied = Self.copy(snapshot, to: .general)
                    } label: {
                        Label(copied == true ? "已复制" : copied == false ? "复制失败" : "复制",
                              systemImage: copied == true ? "checkmark" : "doc.on.doc")
                    }.buttonStyle(.borderless).font(.callout).help("复制完整 Beyla ID")
                        .accessibilityLabel("复制完整 Beyla ID")
                } else {
                    Text(snapshot.account).foregroundColor(palette.muted)
                }
            }
            if let value {
                Text(verbatim: value).font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if snapshot.account.hasPrefix("••••") {
                Text("更新手机 Debug 包后可查看并复制完整 ID。")
                    .font(.caption).foregroundColor(palette.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: value) { _ in copied = nil }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if !Task.isCancelled { copied = nil }
        }
    }
}

private struct CheckPrompt: Identifiable {
    let id = UUID()
    let action, value, revision, title, message: String
}

struct CheckWorkspace: View {
    let target: ProjectTarget
    let palette: ThemePalette
    let model: LogViewModel?
    let logs: (String?) -> Void
    @StateObject private var controller: ProjectCheckController
    @State private var prompt: CheckPrompt?
    @State private var failedOnly = false

    @MainActor init(bridge: ProjectBridge, palette: ThemePalette, model: LogViewModel? = nil, logs: @escaping (String?) -> Void) {
        self.target = bridge.target
        self.palette = palette
        self.model = model
        self.logs = logs
        _controller = StateObject(wrappedValue: ProjectCheckController(bridge: bridge))
    }

    var body: some View {
        VStack(spacing: 0) {
            if let tool = controller.phoneTool, let model {
                ProjectPhonePanel(tool: tool, target: target, model: model, mirror: model.mirror,
                                  palette: palette, reconnect: controller.showCurrentDialog, done: controller.dismissTool)
            } else if let s = controller.state ?? controller.lastKnown {
                if controller.state == nil {
                    HStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                        VStack(alignment: .leading, spacing: 3) {
                            Text("仅显示上次结果 · 正在重新读取手机").fontWeight(.medium)
                            if let error = controller.error { Text(error).font(.callout) }
                        }
                        Spacer()
                        Button("启动应用并连接") { controller.refresh(launch: true) }
                            .disabled(controller.busy).buttonStyle(LogActionStyle(palette: palette))
                    }.foregroundColor(palette.warning).padding(12).background(palette.warning.opacity(0.10))
                }
                HStack(spacing: 0) {
                    ScrollView {
                        settings(s).disabled(controller.busy)
                    }.frame(width: 300).background(palette.panel)
                    Divider()
                    ScrollView {
                        tasks(s).frame(maxWidth: .infinity, alignment: .leading).padding(20)
                    }
                }.disabled(controller.state == nil)
            } else {
                VStack(spacing: 14) {
                    if controller.busy {
                        ProgressView().controlSize(.small)
                        Text("正在读取手机设置…")
                    } else {
                        Image(systemName: "iphone.and.arrow.forward").font(.largeTitle).foregroundColor(palette.accent)
                        Text(controller.incompatible ? "当前安装包无法验证" : "等待手机应用回到前台")
                            .font(.title3).fontWeight(.semibold)
                        Text(controller.error ?? "请将应用切到前台。")
                            .foregroundColor(palette.muted).multilineTextAlignment(.center).frame(maxWidth: 450)
                        HStack {
                            if !controller.incompatible {
                                Text("正在自动重连").foregroundColor(palette.muted)
                                Button("启动应用并连接") { controller.refresh(launch: true) }
                                    .buttonStyle(LogActionStyle(palette: palette, primary: true))
                            }
                        }
                    }
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack(spacing: 10) {
                Button { logs(nil) } label: { Label("操作日志", systemImage: "text.alignleft") }
                    .buttonStyle(.borderless).help("在主窗口查看当前缓存中的 ProjectCheck 日志")
                Spacer()
                if let error = controller.error, controller.state != nil {
                    Text(error).foregroundColor(palette.error)
                } else if !controller.note.isEmpty {
                    Text(controller.note).foregroundColor(palette.muted)
                }
                if let time = controller.updated, controller.state != nil || controller.lastKnown != nil {
                    if controller.busy { ProgressView().controlSize(.small) }
                    Text(time.formatted(date: .omitted, time: .standard)).monospacedDigit().foregroundColor(palette.muted)
                }
                Button { controller.refresh() } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .disabled(controller.busy).buttonStyle(LogActionStyle(palette: palette))
            }.font(.callout).padding(.horizontal, 16).padding(.vertical, 10).background(palette.panel)
        }.background(palette.canvas).onAppear { controller.refresh() }
            .onDisappear { prompt = nil; controller.close() }
            .alert(item: $prompt) { p in
                Alert(title: Text(p.title), message: Text(p.message),
                      primaryButton: .default(Text("确认")) {
                          controller.apply(p.action, value: p.value, revision: p.revision)
                      }, secondaryButton: .cancel(Text("取消")) { controller.confirming(false) })
            }
    }

    private func confirm(_ s: ProjectSnapshot, _ action: String, _ title: String, _ body: String, value: String = "") {
        controller.confirming(true)
        var identity = "\(s.appName ?? s.product) · \(target.serial) · 用户 \(target.user)\n\(s.packageID) · Beyla ID \(s.account)"
        identity += "\n\n当前\(s.test ? "测试服" : "正式服")  \(s.host)"
        if action == "test" || action == "production" {
            identity += "\n目标\(action == "test" ? "测试服" : "正式服")  " + (s.targetHost ?? "")
        }
        prompt = CheckPrompt(action: action, value: value, revision: s.revision,
                             title: title, message: identity + "\n\n" + body)
    }

    private func settings(_ s: ProjectSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(s.appName ?? s.product).font(.title3).fontWeight(.semibold).lineLimit(1)
                Spacer()
                Text("Debug · " + s.versionName).font(.callout).foregroundColor(palette.muted)
            }
            info("产品 / 渠道", s.product + (s.channel.isEmpty ? "" : " / " + s.channel))
            BeylaIDField(snapshot: s, palette: palette)
            Divider()
            HStack {
                Label(s.test ? "测试服" : "正式服", systemImage: s.test ? "testtube.2" : "globe")
                    .foregroundColor(s.test ? palette.accent : palette.warning).fontWeight(.medium)
                Spacer()
                if s.allows("test") {
                    Button("切到测试服") {
                        confirm(s, "test", "切换到测试服？", "将修改手机上的接口环境，已打开的页面可能需要重新进入。")
                    }.buttonStyle(LogActionStyle(palette: palette))
                } else if s.allows("production") {
                    Button("切到正式服") {
                        let simulated = s.controls.contains { $0.id == "ads" && $0.value == "on" }
                        confirm(s, "production", "切换到正式服？", "后续请求将访问真实业务数据。" +
                                (simulated ? "模拟广告仍然开启，后续模拟全屏广告会向正式服登记模拟收入。" : ""))
                    }.buttonStyle(LogActionStyle(palette: palette))
                }
            }
            Text(s.host).font(.caption).foregroundColor(palette.muted).textSelection(.enabled)
            Divider()
            ForEach(s.controls) { control in
                if !s.onPage && s.occupied != true && s.allowed.contains("settings") {
                    setting(control, s)
                } else {
                    info(control.title, control.options.first(where: { $0.id == control.value })?.title ??
                         (control.value == "on" ? "开启" : control.value == "off" ? "关闭" : control.value))
                }
            }
            Text(settingHint(s)).font(.callout).foregroundColor(palette.muted).fixedSize(horizontal: false, vertical: true)
        }.padding(18)
    }

    private func settingHint(_ s: ProjectSnapshot) -> String {
        if s.occupied == true { return "请先在手机画面完成操作或关闭弹窗。" }
        if s.check?.running == true { return "正在执行任务。结束后可退出自检页并调整设置。" }
        if s.onPage { return "退出手机自检页后可以调整设置。" }
        if s.needsProductionUpdate { return "此版手机应用尚不支持正式服调试。" }
        if !s.test { return "设置直接保存到手机。语言会同步国家。正式服的任务上报与领奖会影响当前账号。" }
        return "单项修改保存到手机。语言会同步国家。游戏录屏设置在重新进入页面后生效。"
    }

    private func info(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name).foregroundColor(palette.muted)
            Spacer()
            Text(value).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
        }
    }

    @ViewBuilder private func setting(_ c: ProjectSnapshot.Control, _ s: ProjectSnapshot) -> some View {
        if c.options.isEmpty {
            HStack {
                Text(c.title)
                Spacer()
                Toggle(c.title, isOn: Binding(get: { c.value == "on" }, set: {
                    if c.id == "ads" && $0 && !s.test {
                        confirm(s, "ads", "在正式服开启模拟广告？", "后续模拟全屏广告会向正式服登记模拟收入。任务上报和领奖可能改变当前账号余额。", value: "on")
                    } else {
                        controller.apply(c.id, value: $0 ? "on" : "off", revision: s.revision)
                    }
                })).toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
        } else if c.id == "buildType" {
            HStack {
                Text(c.title)
                Spacer()
                Menu(c.value) {
                    ForEach(c.options) { option in
                        Button(option.title) {
                            confirm(s, "buildType", "将 Build Type 改为 \(option.title)？",
                                    "将保存手机调试覆盖值并刷新推送环境。手动选择的接口地址仍然优先。此操作不会重新编译 APK。", value: option.id)
                        }.disabled(option.id == c.value)
                    }
                }.frame(width: 98)
            }
        } else {
            Picker(c.title, selection: Binding(get: { c.value }, set: {
                controller.apply(c.id, value: $0, revision: s.revision)
            })) {
                if !c.options.contains(where: { $0.id == c.value }) { Text(c.value).tag(c.value) }
                ForEach(c.options) { option in
                    Text(option.title + (option.country.map { " · " + ($0 == "auto" ? "自动" : $0) } ?? "")).tag(option.id)
                }
            }.pickerStyle(.menu)
        }
    }

    @ViewBuilder private func tasks(_ s: ProjectSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Circle().fill(controller.state != nil && s.stableReads == true ? palette.accent : palette.warning)
                    .frame(width: 8, height: 8)
                Text(controller.state == nil ? "上次同步" : s.stableReads == true ? "自动同步" : "手动刷新")
                    .font(.callout).foregroundColor(palette.muted)
                Divider().frame(height: 14)
                Text(s.pageName).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer()
                if s.allows("settingsPage") {
                    Button("打开手机调试页") { controller.apply("settingsPage", revision: s.revision) }
                        .disabled(controller.busy).buttonStyle(LogActionStyle(palette: palette))
                }
            }
            if s.stableReads != true {
                Text("更新手机 Debug 包后可自动同步页面和设置。").font(.callout).foregroundColor(palette.warning)
            }
            if s.occupied == true {
                Label("手机调试页正在操作中", systemImage: "iphone").font(.headline)
                if controller.canResumeTool {
                    Button("继续操作手机画面") { controller.showCurrentDialog() }
                        .disabled(controller.busy).buttonStyle(LogActionStyle(palette: palette, primary: true))
                } else {
                    Text("请先在手机上关闭当前弹窗或返回调试设置。").foregroundColor(palette.muted)
                }
            } else if s.needsProductionUpdate {
                Label("更新手机 Debug 包后可直接在正式服操作。", systemImage: "arrow.down.app")
                    .foregroundColor(palette.warning).fixedSize(horizontal: false, vertical: true)
            } else if !s.onPage {
                if s.shortcuts != nil {
                    Divider()
                    if let wallet = s.wallet {
                        ProjectWalletEditor(wallet: wallet, palette: palette) { action, value in
                            if action == "inspectBalance" {
                                controller.apply(action, revision: s.revision)
                            } else {
                                let title = action == "setBalance" ? "将测试余额设为 \(value) 金币？" : "恢复服务端余额显示？"
                                confirm(s, action, title, "仅影响当前账号在本机的余额和进度显示，不会修改服务端余额或提现资格。", value: value)
                            }
                        }.id(s.revision).disabled(controller.busy || !s.allows("inspectBalance"))
                    } else {
                        Text("测试余额暂不可用，请等待手机账号和国家初始化。").foregroundColor(palette.warning)
                    }
                }
                if let language = s.controls.first(where: { $0.id == "language" }), s.allowed.contains("scenario") {
                    Divider()
                    HStack {
                        Label("快速配置", systemImage: "slider.horizontal.3").font(.headline)
                        Spacer()
                        Menu("选择测试场景") {
                            ForEach(language.options.filter { $0.id != "auto" }) { option in
                                let label = option.title + (option.country.map { " · " + $0 } ?? "")
                                Button(label) {
                                    confirm(s, "scenario", "应用\(label)测试场景？",
                                            "将切换语言和请求国家，开启模拟广告和详细日志。不会启动任务自检。" +
                                            (s.test ? "" : "后续模拟全屏广告会向正式服登记模拟收入，任务上报和领奖可能改变账号余额。"), value: option.id)
                                }
                            }
                        }.fixedSize().disabled(controller.busy)
                    }
                    Text("按语言同步请求国家，开启模拟广告和详细日志。")
                        .foregroundColor(palette.muted).fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                HStack {
                    Label("任务自检", systemImage: "checklist").font(.headline)
                    Spacer()
                    Button("打开手机自检页") { controller.apply("open", revision: s.revision) }
                        .buttonStyle(LogActionStyle(palette: palette, primary: true)).disabled(controller.busy || !s.allows("open"))
                }
                Text("查看当前账号的上次结果。开始或重试任务需要另行确认。")
                    .fixedSize(horizontal: false, vertical: true).foregroundColor(palette.muted)
            } else {
                results(s)
            }
            if !s.onPage && s.occupied != true && !s.needsProductionUpdate { phoneShortcuts(s) }
            Divider()
            Label("本次连接记录", systemImage: "clock.arrow.circlepath").font(.headline)
            ForEach(controller.events) { event in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(event.date.formatted(date: .omitted, time: .standard))
                        .monospacedDigit().foregroundColor(palette.muted)
                    Text(event.message).foregroundColor(event.failed ? palette.error : palette.text)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }.font(.callout)
            }
        }
    }

    @ViewBuilder private func phoneShortcuts(_ s: ProjectSnapshot) -> some View {
        if let available = s.shortcuts {
            Divider()
            HStack {
                Label("手机工具", systemImage: "iphone.gen3.radiowaves.left.and.right").font(.headline)
                Spacer()
                Text("在本窗口操作").font(.callout).foregroundColor(palette.muted)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 2), spacing: 10) {
                ForEach(ProjectPhoneTool.shortcuts.filter { available.contains($0.rawValue) }) { tool in
                    Button {
                        if tool == .adjustPage {
                            confirm(s, tool.rawValue, "打开 Adjust 测试页？", tool.detail + " 打开不会新建收入登记。")
                        } else {
                            controller.apply(tool.rawValue, revision: s.revision)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tool.symbol).foregroundColor(tool == .resetDialog ? palette.warning : palette.accent)
                            Text(tool.title).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 2)
                            Image(systemName: "chevron.right").font(.caption).foregroundColor(palette.muted)
                        }.font(.callout).padding(.horizontal, 10).frame(minHeight: 42).contentShape(Rectangle())
                            .background(palette.panel, in: RoundedRectangle(cornerRadius: 8))
                    }.buttonStyle(.plain).help(tool.detail)
                        .disabled(controller.busy || !s.allows(tool.rawValue))
                }
            }
        } else {
            Text("更新手机 Debug 包后可使用测试余额、游戏录屏和手机工具。")
                .font(.callout).foregroundColor(palette.warning)
        }
    }

    @ViewBuilder private func results(_ s: ProjectSnapshot) -> some View {
        HStack {
            Label("自检结果", systemImage: "checklist").font(.headline)
            Spacer()
            if s.allows("exit") {
                Button("退出手机自检页") { controller.apply("exit", revision: s.revision) }
                    .disabled(controller.busy).buttonStyle(LogActionStyle(palette: palette))
            }
        }
        if let check = s.check {
            if s.covered {
                Text("自检页不在前台。请在手机上返回自检页。").foregroundColor(palette.warning)
            } else if !s.test && (s.allows("start") || check.running) {
                Text("正式服自检会真实上报并可能改变当前账号余额。").foregroundColor(palette.warning)
            }
            checkResults(check, s)
        } else {
            Text("当前账号或环境已变化。请在手机上退出自检页后重新打开。").foregroundColor(palette.warning)
        }
    }

    private func checkResults(_ c: ProjectSnapshot.Check, _ s: ProjectSnapshot) -> some View {
        let failures = c.rows.filter { $0.status == "FAILED" }
        let filtered = failedOnly && !failures.isEmpty ? failures : c.rows
        return VStack(alignment: .leading, spacing: 13) {
            if c.before != "—" || c.after != "—" {
                Text("开始前 \(c.before)  →  \(c.balanceError ? "最近确认" : "当前余额") \(c.after) 金币").monospacedDigit()
            }
            if c.balanceError { Text("余额刷新失败").foregroundColor(palette.warning) }
            if c.historyError { Text("手机自检历史读写失败").foregroundColor(palette.warning) }
            if !s.covered && !c.restoring && !c.running && !s.allows("start") {
                Text("手机暂未允许自检。请核对账号、国家和 Debug 包版本。").foregroundColor(palette.warning)
            }
            if c.initializationFailed { Text("自检初始化失败，请查看手机页面或操作日志。").foregroundColor(palette.error) }
            HStack {
                if c.restoring { Text("正在读取历史结果…") }
                else if c.running {
                    ProgressView().controlSize(.small)
                    Text("正在自检")
                    Spacer()
                    if s.allows("stop") {
                        Button("停止后续任务") { controller.apply("stop", revision: s.revision) }
                            .buttonStyle(LogActionStyle(palette: palette))
                    }
                } else if !s.covered {
                    Button("全部自检") {
                        failedOnly = false
                        confirm(s, "start", "开始全部自检？", "将通过手机执行上报与领奖，可能展示广告并改变当前账号余额。关闭本窗口不会停止手机任务。")
                    }.disabled(!s.allows("start")).buttonStyle(LogActionStyle(palette: palette, primary: true))
                    if c.failed > 0 {
                        Button("重试失败项") {
                            confirm(s, "retry", "重试全部 \(c.failed) 项失败任务？", "将按手机端的恢复规则重试失败项，可能继续已受理的订单并改变当前账号余额。")
                        }.disabled(!s.allows("retry")).buttonStyle(LogActionStyle(palette: palette))
                    }
                }
            }.disabled(controller.busy)
            if c.count > 0 {
                HStack {
                    Text("共 \(c.count) 项 · 通过 \(c.passed) · 失败 \(c.failed)")
                    Spacer()
                    Toggle("只看失败", isOn: $failedOnly).disabled(failures.isEmpty)
                }.font(.callout)
                if c.count > c.rows.count { Text("仅展示前 \(c.rows.count) 项，失败优先。") }
                ForEach(filtered.indices, id: \.self) { i in
                    Divider()
                    taskRow(filtered[i])
                }
            } else if !c.restoring && !c.running && !c.initializationFailed {
                Text("当前账号在此环境暂无记录。打开页面不会启动任务或刷新余额。")
                    .foregroundColor(palette.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func taskRow(_ row: ProjectSnapshot.Row) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(row.name).fontWeight(.medium)
                Spacer()
                Text(row.label).foregroundColor(row.status == "FAILED" ? palette.error :
                                                 row.status == "PASSED" ? palette.accent : palette.muted)
                Button("查日志") { logs(row.code) }.buttonStyle(.borderless).help("在当前缓存中查找包含该任务代码的日志")
            }
            Text(row.code).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            if row.status == "FAILED", let stage = row.failedStage {
                Text("失败步骤 · " + stage).foregroundColor(palette.error)
            }
            Text("上报 \(row.report ? "✓" : "—")   领奖 \(row.claim ? "✓" : "—")   奖励 \(row.reward)   余额 \(row.balance)")
                .font(.callout).monospacedDigit().foregroundColor(palette.muted)
        }
    }
}
