import SwiftUI

struct QALocalDurationView: View {
    let bridge: ProjectBridge
    private var target: ProjectTarget { bridge.target }
    let product: String
    let verify: (QALocalDurations, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: QALocalDurations?
    @State private var drafts = [QALocalDurations.Kind: String]()
    @State private var busy = false
    @State private var problem: String?
    @State private var work: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("手机本地时长", systemImage: "timer").font(.title2.bold())
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("刷新") { perform() }.disabled(busy)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(target.packageID + (snapshot.map { "   ·   " + $0.day + ($0.test ? "   ·   测试服" : "   ·   正式服") } ?? ""))
                .font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            Text("测试值仅在当前账号和环境下当天有效。上报和领奖均在本地模拟，服务端进度和余额不变。")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if let problem {
                Text(problem).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Divider()
            if let snapshot {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(snapshot.kinds, id: \.self) { kind in
                            let tiers = snapshot.rows.filter { $0.kind == kind }
                            if let first = tiers.first { section(snapshot, first: first, tiers: tiers) }
                        }
                    }.padding(.trailing, 5)
                }
                HStack {
                    Button("全部恢复") { perform(.reset(nil)) }.disabled(snapshot.saved.isEmpty)
                    Button("一键达标") { perform(.fill) }
                    Spacer()
                    Button("验证已保存的 \(snapshot.saved.count) 项") { perform(.check, run: true) }
                        .disabled(snapshot.saved.isEmpty || edited(snapshot))
                    Button("全部达标并验证") { perform(.fill, run: true) }
                        .buttonStyle(.borderedProminent)
                }.disabled(busy)
                if edited(snapshot) {
                    Text("输入后请先保存。点击档位或一键达标会直接保存对应时长。").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Spacer()
                if !busy { Text("请在手机上启动新版 Debug 包，并在「任务接口」读取任务清单后刷新。").foregroundStyle(.secondary) }
                Spacer()
            }
        }.padding(20).frame(width: 700, height: 604)
            .background(Color(nsColor: .windowBackgroundColor))
            .interactiveDismissDisabled(busy)
            .onAppear { perform() }
            .onDisappear { work?.cancel() }
    }

    private func edited(_ data: QALocalDurations) -> Bool {
        data.kinds.contains { kind in
            let saved = data.rows.first { $0.kind == kind }?.local
            return drafts[kind, default: ""] != (saved.map(String.init) ?? "")
        }
    }

    private func section(_ data: QALocalDurations, first: QALocalDurations.Tier, tiers: [QALocalDurations.Tier]) -> some View {
        let kind = first.kind
        let value = drafts[kind, default: ""]
        let seconds = Int(value)
        let valid = seconds.map { (0...86400).contains($0) && String($0) == value } ?? false
        return GroupBox {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text(data.label(kind)).font(.headline)
                    Spacer()
                    TextField("0–86400", text: Binding(get: { drafts[kind] ?? "" }, set: { drafts[kind] = $0 }))
                        .multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder).frame(width: 88)
                    Text("秒")
                    Button("保存") { if let seconds { perform(.save(kind, seconds)) } }
                        .disabled(!valid || seconds == first.local)
                    Button("恢复") { perform(.reset(kind)) }.disabled(first.local == nil)
                }
                if kind == .home {
                    Text("只模拟旧首页奖励的领取资格，不启动已停用的计时任务。").font(.caption).foregroundStyle(.secondary)
                }
                if !value.isEmpty && !valid {
                    Text("请输入 0 至 86400 之间的整数秒。").font(.caption).foregroundStyle(.orange)
                }
                ForEach(tiers) { tier in
                    HStack(spacing: 10) {
                        Button(tier.target % 60 == 0 ? "设为 \(tier.target / 60) 分" : "设为 \(tier.target) 秒") { perform(.save(kind, tier.target)) }
                            .help("直接保存 \(tier.target) 秒，当前组的所有档位共用此值。")
                        Text("服务端 \(tier.server) 秒 · \(tier.state)").foregroundStyle(.secondary)
                        Spacer()
                        if let local = tier.local {
                            Text(local >= tier.target ? "本地 \(local) 秒 · 已达标" : "本地 \(local) 秒 · 还差 \(tier.target - local) 秒")
                                .foregroundStyle(local >= tier.target ? Color.green : Color.orange)
                        } else { Text("未设置").foregroundStyle(.secondary) }
                        Button("验证") { perform(.check, run: true, code: tier.code) }
                            .disabled(tier.local == nil || edited(data))
                    }.controlSize(.small).font(.callout.monospacedDigit()).help(tier.code)
                }
            }.padding(5)
        }.disabled(busy)
    }

    private func perform(_ edit: QALocalDurations.Edit? = nil, run: Bool = false, code: String? = nil) {
        guard !busy else { return }
        busy = true
        problem = nil
        work = Task { @MainActor in
            defer { busy = false }
            do {
                let result: QALocalDurations
                if let edit, let snapshot {
                    result = try await bridge.editDurations(edit, snapshot: snapshot)
                } else {
                    result = try await bridge.localDurations(product: product)
                }
                try Task.checkCancellation()
                // Do not discard another group's unfinished input when one group is saved.
                let changedKind: QALocalDurations.Kind?
                switch edit {
                case .save(let kind, _), .reset(let kind?): changedKind = kind
                default: changedKind = nil
                }
                for row in result.rows where changedKind == nil || row.kind == changedKind {
                    drafts[row.kind] = row.local.map(String.init) ?? ""
                }
                snapshot = result
                if run, edit != nil, !result.saved.isEmpty {
                    dismiss()
                    verify(result, code)
                }
            } catch is CancellationError { }
            catch { problem = error.localizedDescription; snapshot = nil }
        }
    }
}
