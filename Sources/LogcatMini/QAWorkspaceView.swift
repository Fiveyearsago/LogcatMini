import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct QAWorkspaceView: View {
    @ObservedObject var qa: QAWorkspace
    let palette: ThemePalette
    let target: ProjectTarget?
    let build: LocalBuildProject?
    @AppStorage("lcqa.trustedProject") private var project = ""
    @State private var confirm = false
    @State private var approval: QATaskApproval?
    @State private var search = ""
    @State private var pendingSingle: String?
    @State private var grade = 0
    @State private var evidence = false
    @State private var expanded: Int?
    @State private var picture: URL?
    @State private var durationEditor = false
    private var green: Color { palette.dark ? Color.mint : Color(red: 0.02, green: 0.48, blue: 0.35) }
    private var matches: Bool { target?.packageID == qa.product?.package && target != nil }
    private var needsList: Bool { qa.plan == .taskAPI && qa.approval(for: target) == nil }
    private var actionTitle: String {
        if qa.busy { return "运行中…" }
        if needsList || (qa.plan == .server && !qa.serverWrite) { return "读取任务清单" }
        if qa.plan == .taskAPI { return qa.withPrerequisites ? "补齐并逐项上报…" : "逐项上报并领取…" }
        return "运行" + qa.plan.rawValue
    }
    private var ready: Bool {
        qa.product != nil && (!qa.deviceRequired || matches) && !qa.busy &&
        (qa.option != "code" || qa.code.range(of: #"^[a-zA-Z0-9_]{1,59}$"#, options: .regularExpression) != nil) &&
        (!qa.serverWrite || needsList || qa.approval(for: target) != nil)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 208).background(palette.panel)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if qa.busy || qa.error != nil || !qa.message.isEmpty { banner }
                if qa.plan == .configuration, let root = qa.root, let product = qa.product {
                    QAConfigurationView(root: root, product: product, palette: palette)
                        .id(root.path + "/" + product.id)
                } else if let record = qa.current {
                    header(record)
                    results(record)
                } else {
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "checklist.checked").font(.system(size: 38)).foregroundColor(palette.accent)
                        Text(qa.busy ? "正在执行回归" : qa.root == nil ? "连接本地测试项目" : "未选择报告").font(.title3.bold())
                        Text(qa.busy ? "结束后将自动显示本轮结果" : qa.root == nil ? "选择包含 lcqa 的项目目录，读取产品和历史报告。" : "选择左侧方案开始。离线回归无需连接手机。")
                            .foregroundColor(palette.muted)
                        if !qa.busy && qa.root != nil { Button("读取历史报告") { qa.refresh() } }
                        if qa.root == nil { Button("选择项目…", action: chooseFolder) }
                        if !qa.busy { Button("打开已有报告…", action: chooseReport).buttonStyle(.link) }
                    }.frame(maxWidth: .infinity)
                    Spacer()
                }
            }.padding(.horizontal, 12).padding(.vertical, 16).frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }.foregroundColor(palette.text).background(palette.canvas).tint(palette.accent)
        .onAppear {
            if qa.root == nil && qa.current == nil {
                let url = project.isEmpty ? build?.root : URL(fileURLWithPath: project)
                if let url, FileManager.default.isExecutableFile(atPath: url.appendingPathComponent("lcqa").path) {
                    qa.configure(url, package: target?.packageID)
                }
            } else if !qa.busy && qa.selection == nil && qa.error == nil { qa.refresh() }
        }
        .onChange(of: target) { next in
            durationEditor = false
            qa.taskScope = nil; qa.registerAds = false; confirm = false; approval = nil; pendingSingle = nil
            if !qa.busy, let product = qa.products.first(where: { $0.package == next?.packageID }) {
                qa.productID = product.id
            }
        }
        .onChange(of: qa.productID) { _ in
            durationEditor = false
            pendingSingle = nil; qa.history = []; qa.taskScope = nil; qa.registerAds = false; qa.error = nil; qa.message = ""
            qa.refresh()
        }
        .onChange(of: qa.selection) { _ in
            grade = qa.current?.report.counts.failed == 0 ? 0 : 2
            expanded = nil; search = ""; evidence = qa.current?.report.showStepsFirst == true
            if let code = pendingSingle, qa.selection != nil {
                pendingSingle = nil
                if qa.current?.report.title == "task list list", let single = qa.approval(for: target, singleCode: code) {
                    approval = single
                    confirm = true
                } else {
                    qa.error = qa.quickSupported == false ? "请覆盖安装新版 Debug 包后再单项上报。" : "当前清单没有可上报的对应任务，请重新核对。"
                }
            }
        }
        .alert("确认写入\(approval?.scope.label ?? "当前环境")", isPresented: $confirm) {
            Button("取消", role: .cancel) { approval = nil }
            Button(approval?.retry == nil ? "确认上报并领取" : "确认重试未通过项", role: .destructive) {
                guard let approval, ready, approval == qa.approval(for: target, retryOnly: approval.retry != nil, singleCode: approval.singleCode) else {
                    qa.error = "设备、账号或方案已变化，请重新核对。"
                    return
                }
                qa.run(target: target, build: build, confirmed: approval)
            }
        } message: {
            if let approval {
                let action = approval.singleCode.map { "单项上报  " + $0 + "，有订单即领取。" } ??
                    approval.retry.map { "重试上轮未通过的 \($0.count) 项。已有订单优先恢复。" } ??
                    (qa.plan == .taskAPI ? "逐项上报可执行任务，有订单即领取。已有订单优先恢复。" : approval.task.joined(separator: " "))
                let conditions = approval.singleCode.flatMap { code in
                    qa.current?.report.checks.first { $0.name == code }?.conditionLines.prefix(2).joined(separator: "\n")
                } ?? ""
                let extra = approval.withPrerequisites ? "将按需重复执行关联前置任务，可能额外消耗次数、道具并领取多笔奖励。\n" : ""
                Text("\(qa.product?.name ?? "") · \(approval.scope.target.serial) · \(approval.scope.account)\n\(action)\n" + (conditions.isEmpty ? "" : conditions + "\n") + extra +
                     (approval.scope.test ? "将上报任务并领取测试奖励，可能改变测试余额。" : "将向正式服上报任务并领取奖励，可能改变真实账号的任务进度和余额。") +
                     (approval.registerAds ? "\n需要广告的任务会向\(approval.scope.label)登记模拟广告收入。" : "不会自动登记模拟广告收入。"))
            }
        }
        .sheet(isPresented: $durationEditor) {
            if let target, matches {
                QALocalDurationView(bridge: ProjectBridge(target: target), product: qa.productID) { snapshot, code in
                    qa.verifySavedDurations(snapshot, only: code, build: build)
                }
            }
        }
        .sheet(isPresented: Binding(get: { picture != nil }, set: { if !$0 { picture = nil } })) {
            if let url = picture, let image = NSImage(contentsOf: url) {
                VStack {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 540, maxHeight: 680)
                    Button("关闭") { picture = nil }.keyboardShortcut(.cancelAction)
                }.padding()
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("测试方案").font(.headline)
                Spacer()
                Button(action: chooseFolder) { Image(systemName: "folder") }
                    .help(qa.root?.path ?? "选择测试项目").buttonStyle(.borderless)
            }
            Picker("产品", selection: $qa.productID) {
                ForEach(qa.products) { Text($0.name).tag($0.id) }
            }.labelsHidden().frame(maxWidth: .infinity)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    forPlans(false)
                    Divider().padding(.vertical, 6)
                    forPlans(true)
                }
            }
            Divider()
            if qa.plan == .configuration {
                Text("选择产品即可核对本地配置。无需手机，不会运行任务。")
                    .font(.caption).foregroundColor(palette.muted).fixedSize(horizontal: false, vertical: true)
            } else {
                controls
            }
        }.padding(14).disabled(qa.busy)
    }

    @ViewBuilder private var controls: some View {
        if qa.plan != .taskAPI {
            Picker("场景", selection: $qa.option) {
                ForEach(qa.plan.options, id: \.0) { Text($0.1).tag($0.0) }
            }.labelsHidden().frame(maxWidth: .infinity)
        }
        if qa.option == "code" {
            TextField("task_code", text: $qa.code).textFieldStyle(.roundedBorder)
        }
        if qa.option == "verifying" {
            Stepper("第 \(qa.day) 天", value: $qa.day, in: 1...30)
        }
        if qa.serverPlan, let scope = qa.taskScope, scope.target == target {
            HStack {
                Text(scope.label).fontWeight(.semibold).foregroundColor(scope.test ? palette.accent : palette.warning)
                Text(scope.account).monospaced().textSelection(.enabled)
            }.font(.caption)
            if qa.serverWrite {
                if qa.plan == .taskAPI {
                    Toggle("自动补齐前置条件", isOn: $qa.withPrerequisites).font(.caption)
                        .disabled(qa.quickSupported != true)
                        .help("按需补跑游戏次数、收集道具或累计进度。真实时长、时段和预约以服务端为准。")
                }
                Toggle("登记模拟广告收入", isOn: $qa.registerAds).font(.caption)
                    .help("按需向\(scope.label)登记模拟广告收入，需先开启手机上的模拟广告。")
                if qa.simulationEnabled == false {
                    Text("手机模拟广告已关闭。可在「手机调试」开启后重新读取清单。")
                        .font(.caption).foregroundColor(palette.warning).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        if qa.plan == .taskAPI {
            Button { durationEditor = true } label: {
                Label("手机本地时长…", systemImage: "timer").frame(maxWidth: .infinity)
            }.disabled(!matches).help("修改手机上的测试秒数，按保存值模拟上报和领奖。")
            Button("本地模拟任务达标") {
                qa.choose(.task)
                qa.option = "ready"
                qa.run(target: nil, build: build)
            }.buttonStyle(.link).font(.caption).disabled(qa.product == nil)
                .help("在本机运行达标样本，覆盖游戏、连接及充电时长，无需连接手机。")
        }
        if qa.serverWrite && matches && !needsList {
            Button(qa.approval(for: target) == nil ? "先读取当前任务清单" : "重新读取任务清单") {
                qa.run(target: target, build: build, readListOnly: true)
            }.buttonStyle(.link).font(.caption)
        }
        if qa.deviceRequired && !matches {
            Text("请在顶部选择对应的 Debug 包").font(.caption).foregroundColor(palette.warning)
        } else {
            Text(hint).font(.caption).foregroundColor(palette.muted).fixedSize(horizontal: false, vertical: true)
        }
        if let retry = qa.approval(for: target, retryOnly: true)?.retry {
            Button {
                approval = qa.approval(for: target, retryOnly: true)
                confirm = approval != nil
            } label: {
                Label((qa.withPrerequisites ? "补齐并重试 " : "仅重试未通过 ") + "\(retry.count) 项", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity).padding(.vertical, 3)
            }.disabled(!ready).help(qa.withPrerequisites ? "仅为未通过项按需补跑关联前置，可能重复上报已经通过的来源任务。" : "只检查上轮未通过项，已通过项不会再次上报。")
        }
        Button {
            if needsList { qa.run(target: target, build: build, readListOnly: true) }
            else if qa.serverWrite { approval = qa.approval(for: target); confirm = approval != nil }
            else { qa.run(target: target, build: build) }
        } label: {
            Label(actionTitle, systemImage: needsList ? "list.bullet" : "play.fill")
                .font(.body.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 4)
        }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!ready).keyboardShortcut(.return, modifiers: .command)
    }

    private var hint: String {
        if qa.plan == .task && qa.option == "ready" { return "只在本机模拟已达标样本，含游戏、连接及充电时长。不会改变手机进度或余额。" }
        if qa.plan == .ui { return "沿用手机当前环境，本地模拟提现。完整流程会重启应用两次，结束后恢复演练设置。" }
        if qa.plan == .preset || qa.plan == .nextAd { return "仅限自动化演练。结束时选择「恢复原设置」。" }
        if qa.plan == .taskAPI {
            if !needsList && qa.quickSupported == false { return "单项上报和补齐前置需覆盖安装新版 Debug 包，再重新读取清单。" }
            if qa.withPrerequisites { return "前置可多次上报和领奖。时长、时段及预约仍需服务端确认。" }
            if !needsList && qa.retrySupported == false { return "仅重试未通过需覆盖安装新版 Debug 包，再重新读取清单。" }
            return needsList ? "先读取手机当前环境和任务清单。确认后才会上报、领奖。" : "每个可执行任务上报一次，有订单即领取。条件不足时记录原因。"
        }
        if qa.plan == .server {
            return qa.serverWrite ? "上报和领取会改变当前账号，执行前需确认。" : "跟随手机当前环境，只读任务配置，不上报或领奖。"
        }
        return qa.deviceRequired ? "使用顶部已选设备和应用。" : "本机离线样本 · 无需连接手机"
    }

    private func forPlans(_ device: Bool) -> some View {
        ForEach(QAPlan.allCases.filter { $0.onDevice == device }) { item in
            let active = qa.plan == item
            Button { qa.choose(item) } label: {
                HStack(spacing: 9) {
                    Image(systemName: item.icon).frame(width: 18)
                    Text(item.rawValue).fontWeight(active ? .semibold : .regular)
                    Spacer()
                    if active { Image(systemName: "chevron.right").font(.caption2.bold()) }
                }.padding(.horizontal, 10).padding(.vertical, 7)
                    .background(active ? palette.accent.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .foregroundColor(active ? palette.accent : palette.text).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }

    private var banner: some View {
        HStack {
            if qa.busy { ProgressView().controlSize(.small) }
            Text(qa.error ?? qa.message).font(.callout).foregroundColor(qa.error == nil ? palette.accent : palette.error)
                .lineLimit(3).textSelection(.enabled)
            Spacer()
            if qa.busy {
                if let fraction = qa.progress { ProgressView(value: min(1, fraction)).frame(width: 86) }
                if qa.stopCommand != nil { Button("停止后续任务") { qa.stopDevice() } }
                if !qa.deviceRequired { Button("取消") { qa.cancelLocal() } }
            } else { Button { qa.error = nil; qa.message = "" } label: { Image(systemName: "xmark") }.buttonStyle(.plain) }
        }.padding(10).background(palette.chip, in: RoundedRectangle(cornerRadius: 8))
    }

    private func header(_ record: QARecord) -> some View {
        let r = record.report
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(r.title == "task run once" ? "任务接口" : r.label).font(.title2.bold()).lineLimit(1)
                        Text(r.statusLabel).font(.caption.bold()).foregroundColor(r.status == "LISTED" ? palette.accent :
                            r.status == "PASS" ? green : r.status == "PARTIAL" ? palette.warning : palette.error)
                        Text(r.device.map { "手机 " + $0.device + " · " + ($0.environment == "test" ? "测试服" :
                            $0.environment == "production" ? "正式服" : "未连接") }
                             ?? "本机离线").font(.caption).foregroundColor(palette.muted).lineLimit(1)
                    }
                    Text(r.timestamp + "  ·  " + String(format: "%.1f 秒", r.elapsed) + "  ·  " + r.commit + (r.dirty ? "*" : ""))
                        .font(.caption.monospacedDigit()).foregroundColor(palette.muted).lineLimit(1)
                }
                Spacer()
                Menu {
                    ForEach(qa.history) { item in
                        Button(item.report.timestamp + "   " + item.report.label + "   " + item.report.statusLabel) {
                            qa.selection = item.id
                        }
                    }
                } label: { Label("历史", systemImage: "clock.arrow.circlepath") }.fixedSize()
                Menu {
                    Button("打开已有报告…", action: chooseReport)
                    Divider()
                    Button("在 Finder 中查看") { NSWorkspace.shared.activateFileViewerSelecting([record.id]) }
                    ForEach(["md", "csv", "json"], id: \.self) { ext in
                        Button("打开 " + ext.uppercased()) { NSWorkspace.shared.open(record.id.deletingPathExtension().appendingPathExtension(ext)) }
                    }
                    let inventory = record.id.deletingLastPathComponent().appendingPathComponent("inventory.csv")
                    if FileManager.default.fileExists(atPath: inventory.path) {
                        Button("打开任务覆盖清单") { NSWorkspace.shared.open(inventory) }
                    }
                    Button("复制报告路径") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(record.id.path, forType: .string) }
                } label: { Label("报告", systemImage: "square.and.arrow.up") }.fixedSize()
                Button { qa.refresh() } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless).help("刷新本地报告")
            }
            HStack(spacing: 6) {
                Text(r.packageID + "  ·  v" + (r.device?.version ?? r.version)).font(.caption.monospaced())
                    .foregroundColor(palette.muted).lineLimit(1).truncationMode(.middle)
                if ["task run duration", "task run saved"].contains(r.title), let origin = qa.durationOrigin, qa.history.contains(where: { $0.id == origin }) {
                    Button("返回手机报告") { qa.choose(.taskAPI); qa.selection = origin }.buttonStyle(.link).disabled(qa.busy)
                } else if r.run?.singleTask != nil, let previous = qa.lastTaskList, qa.history.contains(where: { $0.id == previous }) {
                    Button("返回上次列表") { qa.selection = previous }.buttonStyle(.link).disabled(qa.busy)
                } else if r.status == "LISTED" && qa.plan != .taskAPI && matches && r.packageID == qa.product?.package {
                    Button("验证任务接口") { qa.choose(.taskAPI) }.buttonStyle(.link).disabled(qa.busy)
                } else if let scope = qa.taskScope, scope.target == target, r.state?.account == scope.account,
                   r.packageID == qa.product?.package && !qa.serverPlan {
                    Button("查看服务端任务") { qa.choose(.server) }.buttonStyle(.link).disabled(qa.busy)
                }
            }
            if !qa.pendingDurations.isEmpty {
                HStack(spacing: 8) {
                    Button("本地补测时长 \(qa.pendingDurations.count) 项") {
                        qa.simulateDurations(build: build)
                    }.controlSize(.small).disabled(qa.busy)
                    Text("按报告进度模拟达标和领奖，不写入手机账号。")
                        .font(.caption).foregroundColor(palette.muted).fixedSize(horizontal: false, vertical: true)
                }
            } else if r.title == "task run saved" {
                HStack {
                    Button("修改本地时长…") { durationEditor = true }.disabled(!matches || qa.busy).controlSize(.small)
                    Text("按手机保存的秒数验证，未达标的档位不发起模拟上报和领奖。")
                        .font(.caption).foregroundColor(palette.muted).textSelection(.enabled)
                }
            } else if r.title == "task run duration" {
                Text("仅本机模拟。旧首页任务只模拟开放资格，手机进度和真实余额不变。")
                    .font(.caption).foregroundColor(palette.muted).textSelection(.enabled)
            }
            if let summary = r.run?.summary {
                Text(summary).font(.caption.monospacedDigit()).textSelection(.enabled).foregroundColor(palette.text)
                    .fixedSize(horizontal: false, vertical: true).frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 10) {
                if let listed = r.counts.listed, listed > 0 {
                    metric("已列出", listed, "list.bullet", palette.accent, 4)
                } else {
                    metric("通过", r.counts.passed, "checkmark.circle.fill", green, 1)
                }
                metric("失败", r.counts.failed, "xmark.circle.fill", palette.error, 2)
                metric("待验证", r.counts.pending, "clock.fill", palette.warning, 3)
            }
        }
    }

    private func metric(_ label: String, _ count: Int, _ icon: String, _ color: Color, _ filter: Int) -> some View {
        Button { grade = grade == filter ? 0 : filter; evidence = false; expanded = nil } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundColor(color)
                Text(label).font(.callout).foregroundColor(palette.muted)
                Spacer()
                Text(String(count)).font(.system(size: 23, weight: .semibold, design: .rounded)).monospacedDigit()
            }.padding(.horizontal, 8).padding(.vertical, 11).background(palette.field, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(grade == filter ? color : palette.line, lineWidth: grade == filter ? 1.5 : 0.7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help("筛选" + label)
    }

    private func results(_ item: QARecord) -> some View {
        let r = item.report
        let list = evidence ? r.facts : r.checks
        let rows = list.indices.filter { i in
            (grade == 0 || list[i].grade == grade) && (search.isEmpty || list[i].searchable.localizedCaseInsensitiveContains(search))
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("结果", selection: $evidence) {
                    Text("检查项 \(r.checks.count)").tag(false)
                    if !r.facts.isEmpty { Text((r.taskAPI ? "未执行 " : r.status == "LISTED" ? "未下发 " : "步骤证据 ") + String(r.facts.count)).tag(true) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    .onChange(of: evidence) { _ in grade = 0; expanded = nil }
                if grade != 0 { Button("清除筛选") { grade = 0 }.buttonStyle(.link).font(.caption) }
                Spacer()
                Button { copy(rows.map { list[$0].copyText }.joined(separator: "\n\n")) } label: {
                    Image(systemName: "doc.on.doc")
                }.buttonStyle(.borderless).disabled(rows.isEmpty).help("复制当前筛选结果")
                HStack {
                    Image(systemName: "magnifyingglass").foregroundColor(palette.muted)
                    TextField("搜索结果", text: $search).textFieldStyle(.plain)
                    if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain) }
                }.padding(7).frame(minWidth: 72, maxWidth: 170).background(palette.field, in: RoundedRectangle(cornerRadius: 7))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if rows.isEmpty { Text("没有匹配项").padding(20).foregroundColor(palette.muted) }
                    ForEach(rows, id: \.self) { i in
                        resultRow(list[i], i, item.id.deletingLastPathComponent())
                        Divider().padding(.leading, 36)
                    }
                }
            }.background(palette.field, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.line, lineWidth: 0.7))
            Label("未覆盖  " + r.unverified.joined(separator: "、"), systemImage: "info.circle")
                .font(.caption).foregroundColor(palette.muted).lineLimit(2)
        }
    }

    private func resultRow(_ row: QAReport.Check, _ index: Int, _ folder: URL) -> some View {
        let color = row.grade == 4 ? palette.accent : row.grade == 1 ? green : row.grade == 2 ? palette.error : palette.warning
        let isPicture = row.source == "UI" && row.detail?.range(of: #"^[0-9]+-[a-zA-Z0-9_]+\.png$"#, options: .regularExpression) != nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Button { toggle(row, index, isPicture, folder) } label: {
                    Image(systemName: row.grade == 4 ? "info.circle" : row.grade == 1 ? "checkmark.circle" : row.grade == 2 ? "xmark.circle" : "clock")
                        .foregroundColor(color)
                }.buttonStyle(.plain)
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.caption).font(row.caption == row.name ? .system(.callout, design: .monospaced) : .body)
                        .fixedSize(horizontal: false, vertical: true).help(row.name)
                    if let summary = row.apiSummary {
                        Text(summary).font(.caption.monospacedDigit()).foregroundColor(row.currentClaim == true ? green : palette.muted)
                    }
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle()).onTapGesture { toggle(row, index, isPicture, folder) }
                if row.prerequisiteOnly == true {
                    Text("前置").font(.caption).foregroundColor(palette.accent)
                }
                Text(row.source).font(.caption2.weight(.medium)).foregroundColor(palette.muted).textSelection(.enabled)
                    .padding(.horizontal, 6).padding(.vertical, 3).background(palette.chip, in: Capsule())
                Text(row.status == "CAPTURED" ? "截图" : row.status == "LISTED" ? "已列出" : row.grade == 1 ? "通过" : row.grade == 2 ? "失败" : "待验证")
                    .font(.caption.weight(.medium)).foregroundColor(color).textSelection(.enabled)
                Button { copy(row.copyText) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless).help("复制本项和全部回执")
                if !evidence, row.isTaskEntry, qa.current?.imported == false {
                    if row.durationGap != nil && qa.current?.report.packageID == qa.product?.package {
                        Button("模拟") { qa.simulateDurations(only: row.name, build: build) }
                            .controlSize(.small).disabled(qa.busy).help("仅在本机补测这项时长任务，不会写入手机或真实账号")
                    }
                    Button("上报") { single(row.name) }.controlSize(.small)
                        .disabled(qa.busy || !matches || qa.current?.report.packageID != qa.product?.package)
                        .help("仅上报该任务并领取。执行前核对设备、账号和前置条件。")
                }
                Button { toggle(row, index, isPicture, folder) } label: {
                    Image(systemName: isPicture ? "photo" : expanded == index ? "chevron.down" : "chevron.right")
                        .font(.caption).foregroundColor(palette.muted).frame(width: 14, height: 20)
                }.buttonStyle(.plain)
            }
            if expanded == index || row.grade == 2 {
                VStack(alignment: .leading, spacing: 5) {
                    if row.caption != row.name { Text(row.name).font(.caption.monospaced()).foregroundColor(palette.muted) }
                    if row.reportOrigin == "recovery_or_prior" { Text("来自已受理订单或历史恢复").foregroundColor(palette.warning) }
                    ForEach(row.conditionLines, id: \.self) { line in
                        Text(line).foregroundColor(palette.muted).monospacedDigit()
                    }
                    if row.durationGap != nil, row.name.hasPrefix("HOME_CHARGE_"), qa.current?.report.product == "wifiPop",
                       let minutes = row.progressTarget.flatMap(Int.init).map({ $0 / 60 }) {
                        Text("WiFiPop 首页领取使用 WIFI_CONNECT_\(minutes)_MIN，两项不共用领取回执。")
                            .foregroundColor(palette.warning)
                    }
                    if let suite = row.suite { Text(suite).font(.caption).foregroundColor(palette.muted) }
                    if let detail = row.detail, !detail.isEmpty {
                        if isPicture {
                            Button("查看页面截图") { showPicture(detail, folder) }.buttonStyle(.link)
                        } else { Text(detail).foregroundColor(row.grade == 2 ? palette.error : palette.muted) }
                    }
                    if let receipts = row.receipts {
                        if let balance = row.balance { Text("刷新后余额 " + balance).monospacedDigit() }
                        ForEach(Array(receipts.enumerated()), id: \.offset) { _, receipt in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(receipt.summary).monospacedDigit()
                                Text(receipt.references).font(.caption.monospaced()).foregroundColor(palette.muted)
                            }.padding(.vertical, 3)
                        }
                        if receipts.isEmpty { Text("本轮没有收到上报或领奖接口回执").foregroundColor(palette.muted) }
                    } else if let report = row.report, let claim = row.claim {
                        Text("上报 \(report ? "✓" : "—")     领取 \(claim ? "✓" : "—")     奖励 \(row.reward ?? "—")     余额 \(row.balance ?? "—")")
                    }
                    ForEach(Array((row.stages ?? []).enumerated()), id: \.offset) { _, stage in
                        Label(stage.stage + (stage.offer_id.map { "   ·   " + String($0.prefix(10)) } ?? ""),
                              systemImage: stage.ok ? "checkmark" : "xmark").foregroundColor(stage.ok ? green : palette.error)
                    }
                }.padding(.leading, 24).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(.horizontal, 12).padding(.vertical, 10)
            .background(expanded == index ? palette.accent.opacity(0.055) : .clear)
            .contextMenu {
                Button("复制名称") { copy(row.name) }
                Button("复制本项和全部回执") { copy(row.copyText) }
            }
    }

    private func toggle(_ row: QAReport.Check, _ index: Int, _ isPicture: Bool, _ folder: URL) {
        if isPicture, let detail = row.detail { showPicture(detail, folder) }
        else { expanded = expanded == index ? nil : index }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func single(_ code: String) {
        guard !qa.busy, matches, qa.current?.imported == false else { return }
        if qa.plan != .taskAPI {
            let ads = qa.serverPlan && qa.registerAds
            qa.choose(.taskAPI)
            qa.registerAds = ads
        }
        if let value = qa.approval(for: target, singleCode: code) {
            approval = value
            confirm = true
        } else {
            // A historical row may select a code, but never supply the writable account or device.
            pendingSingle = code
            qa.run(target: target, build: build, readListOnly: true)
        }
    }

    private func showPicture(_ name: String, _ folder: URL) {
        guard let url = qa.preview(name, in: folder), NSImage(contentsOf: url) != nil else {
            qa.error = "这张截图已移动或无法读取。"
            return
        }
        picture = url
    }

    private func chooseReport() {
        let panel = NSOpenPanel()
        panel.title = "打开回归报告"
        panel.message = "选择 report.json。截图需与报告放在同一目录。"
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { qa.openReport(url) }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "选择信任的 Android 测试项目"
        panel.message = "运行时将执行该目录下的 lcqa。"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            qa.configure(url, package: target?.packageID)
            if qa.root == url { project = url.path }
        }
    }
}
