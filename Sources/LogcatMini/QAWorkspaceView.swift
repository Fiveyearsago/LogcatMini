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
    @State private var grade = 0
    @State private var evidence = false
    @State private var expanded: Int?
    @State private var picture: URL?
    private var green: Color { palette.dark ? Color.mint : Color(red: 0.02, green: 0.48, blue: 0.35) }
    private var matches: Bool { target?.packageID == qa.product?.package && target != nil }
    private var ready: Bool {
        qa.product != nil && (!qa.deviceRequired || matches) && !qa.busy &&
        (qa.option != "code" || qa.code.range(of: #"^[a-zA-Z0-9_]{1,59}$"#, options: .regularExpression) != nil) &&
        (!qa.serverWrite || qa.approval(for: target) != nil)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 208).background(palette.panel)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if qa.busy || qa.error != nil || !qa.message.isEmpty { banner }
                if let record = qa.current {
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
            qa.taskScope = nil; qa.registerAds = false; confirm = false; approval = nil
            if !qa.busy, let product = qa.products.first(where: { $0.package == next?.packageID }) {
                qa.productID = product.id
            }
        }
        .onChange(of: qa.productID) { _ in
            qa.history = []; qa.taskScope = nil; qa.registerAds = false; qa.error = nil; qa.message = ""
            qa.refresh()
        }
        .onChange(of: qa.selection) { _ in
            grade = qa.current?.report.counts.failed == 0 ? 0 : 2
            expanded = nil; search = ""; evidence = qa.current?.report.showStepsFirst == true
        }
        .alert("确认写入\(approval?.scope.label ?? "当前环境")", isPresented: $confirm) {
            Button("取消", role: .cancel) { approval = nil }
            Button("确认上报并领取", role: .destructive) {
                guard let approval, ready, approval == qa.approval(for: target) else {
                    qa.error = "设备、账号或方案已变化，请重新核对。"
                    return
                }
                qa.run(target: target, build: build, confirmed: approval)
            }
        } message: {
            if let approval {
                Text("\(qa.product?.name ?? "") · \(approval.scope.target.serial) · \(approval.scope.account)\n\(approval.task.joined(separator: " "))\n" +
                     (approval.scope.test ? "将上报任务并领取测试奖励，可能改变测试余额。" : "将向正式服上报任务并领取奖励，可能改变真实账号的任务进度和余额。") +
                     (approval.registerAds ? "还将登记测试广告收入。" : "不会自动模拟广告收入。"))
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
            Picker("场景", selection: $qa.option) {
                ForEach(qa.plan.options, id: \.0) { Text($0.1).tag($0.0) }
            }.labelsHidden().frame(maxWidth: .infinity)
            if qa.option == "code" {
                TextField("task_code", text: $qa.code).textFieldStyle(.roundedBorder)
            }
            if qa.option == "verifying" {
                Stepper("第 \(qa.day) 天", value: $qa.day, in: 1...30)
            }
            if qa.plan == .server, let scope = qa.taskScope, scope.target == target {
                HStack {
                    Text(scope.label).fontWeight(.semibold).foregroundColor(scope.test ? palette.accent : palette.warning)
                    Text(scope.account).monospaced().textSelection(.enabled)
                }.font(.caption)
                if qa.serverWrite && scope.test {
                    Toggle("登记测试广告收入", isOn: $qa.registerAds).font(.caption)
                }
            }
            if qa.serverWrite && matches {
                Button(qa.approval(for: target) == nil ? "先读取当前任务清单" : "重新读取任务清单") {
                    qa.run(target: target, build: build, readListOnly: true)
                }.buttonStyle(.link).font(.caption)
            }
            if qa.deviceRequired && !matches {
                Text("请在顶部选择对应的 Debug 包").font(.caption).foregroundColor(palette.warning)
            } else {
                Text(hint).font(.caption).foregroundColor(palette.muted).fixedSize(horizontal: false, vertical: true)
            }
            Button {
                if qa.serverWrite { approval = qa.approval(for: target); confirm = approval != nil }
                else { qa.run(target: target, build: build) }
            } label: {
                Label(qa.busy ? "运行中…" : qa.plan == .server && !qa.serverWrite ? "读取任务清单" : "运行" + qa.plan.rawValue, systemImage: "play.fill")
                    .font(.body.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 4)
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!ready).keyboardShortcut(.return, modifiers: .command)
        }.padding(14).disabled(qa.busy)
    }

    private var hint: String {
        if qa.plan == .ui { return "沿用手机当前环境，本地模拟提现。完整流程会重启应用两次，结束后恢复演练设置。" }
        if qa.plan == .preset || qa.plan == .nextAd { return "仅限自动化演练。结束时选择「恢复原设置」。" }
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
                        Text(r.label).font(.title2.bold()).lineLimit(1)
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
                if let scope = qa.taskScope, scope.target == target, r.state?.account == scope.account,
                   r.packageID == qa.product?.package && qa.plan != .server {
                    Button("查看服务端任务") { qa.choose(.server) }.buttonStyle(.link).disabled(qa.busy)
                }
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
                    if !r.facts.isEmpty { Text((r.status == "LISTED" ? "未下发 " : "步骤证据 ") + String(r.facts.count)).tag(true) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    .onChange(of: evidence) { _ in grade = 0; expanded = nil }
                if grade != 0 { Button("清除筛选") { grade = 0 }.buttonStyle(.link).font(.caption) }
                Spacer()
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
            Button {
                if isPicture, let detail = row.detail { showPicture(detail, folder) }
                else { expanded = expanded == index ? nil : index }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: row.grade == 4 ? "info.circle" : row.grade == 1 ? "checkmark.circle" : row.grade == 2 ? "xmark.circle" : "clock")
                        .foregroundColor(color)
                    Text(row.caption).font(row.caption == row.name ? .system(.callout, design: .monospaced) : .body).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if isPicture { Image(systemName: "photo").foregroundColor(palette.accent) }
                    Text(row.source).font(.caption2.weight(.medium)).foregroundColor(palette.muted)
                        .padding(.horizontal, 6).padding(.vertical, 3).background(palette.chip, in: Capsule())
                    Text(row.status == "CAPTURED" ? "截图" : row.status == "LISTED" ? "已列出" : row.grade == 1 ? "通过" : row.grade == 2 ? "失败" : "待验证")
                        .font(.caption.weight(.medium)).foregroundColor(color)
                    Image(systemName: expanded == index ? "chevron.down" : "chevron.right").font(.caption2).foregroundColor(palette.muted)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(row.name)
            if expanded == index || row.grade == 2 {
                VStack(alignment: .leading, spacing: 5) {
                    if row.caption != row.name { Text(row.name).font(.caption.monospaced()).foregroundColor(palette.muted) }
                    if row.reportOrigin == "recovery_or_prior" { Text("来自已受理订单或历史恢复").foregroundColor(palette.warning) }
                    if let suite = row.suite { Text(suite).font(.caption).foregroundColor(palette.muted) }
                    if let detail = row.detail, !detail.isEmpty {
                        if isPicture {
                            Button("查看页面截图") { showPicture(detail, folder) }.buttonStyle(.link)
                        } else { Text(detail).foregroundColor(row.grade == 2 ? palette.error : palette.muted) }
                    }
                    if let report = row.report, let claim = row.claim {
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
