import Foundation
import SwiftUI

struct QAProduct: Identifiable, Equatable {
    let id: String
    let package: String
    let name: String

    static func load(_ root: URL) -> [QAProduct] {
        struct Product: Decodable {
            struct Identity: Decodable { let applicationId, appName: String }
            struct UI: Decodable { let displayName: String? }
            let productId: String
            let identity: Identity
            let ui: UI?
        }
        let folder = root.appendingPathComponent("products")
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url -> QAProduct? in
            guard let data = try? Data(contentsOf: url.appendingPathComponent("product.json")),
                  let p = try? JSONDecoder().decode(Product.self, from: data),
                  p.productId == url.lastPathComponent,
                  p.productId.range(of: #"^[a-zA-Z][a-zA-Z0-9_]*$"#, options: .regularExpression) != nil else { return nil }
            return QAProduct(id: p.productId, package: p.identity.applicationId,
                             name: p.ui?.displayName ?? p.identity.appName)
        }.sorted { $0.id < $1.id }
    }
}

struct QAReport: Decodable {
    struct Counts: Decodable {
        let passed, failed, pending: Int
        let listed: Int?
    }
    struct Stage: Decodable {
        let stage: String
        let ok: Bool
        let offer_id, reportRequestId, claimRequestId, request_id: String?
    }
    struct Retry: Decodable, Equatable {
        let run: String
        let count: Int
        let legacy: Bool
    }
    struct TaskRun: Decodable {
        let run: String?
        let retry: Retry?
        let newReports, newClaims, recovered: Int?
        let simulatedAdsAuthorized, withPrerequisites: Bool?
        let singleTask: String?
        let before, after: String?
        var summary: String? {
            let simulation = simulatedAdsAuthorized == true ? "已授权模拟广告登记" : nil
            guard let newReports, let newClaims, let recovered else { return simulation }
            var text = "本轮上报 \(newReports) 项  ·  确认领奖 \(newClaims) 项  ·  历史恢复 \(recovered) 项"
            if withPrerequisites == true { text += "  ·  已启用前置补齐" }
            if let simulation { text += "  ·  " + simulation }
            if let before, let after { text += "   ·   余额 \(before) → \(after)" }
            return text
        }
    }
    struct Receipt: Decodable {
        let action, requestRef: String
        let httpStatus, resultCode: Int?
        let idempotent: Bool?
        let status, state, requestStatus, errorCode, offerRef, reward, coins, balance, progress, target: String?
        var summary: String {
            var fields = [action == "report" ? "上报" : "领奖"]
            if let httpStatus { fields.append("HTTP \(httpStatus)") }
            if let resultCode { fields.append("业务码 \(resultCode)") }
            fields += [status, state, requestStatus, errorCode].compactMap { $0 }
            if idempotent == true { fields.append("幂等重放") }
            if let reward { fields.append((action == "report" ? "上报奖励 " : "领奖金额 ") + reward) }
            if let coins { fields.append("报价 " + coins) }
            if let progress { fields.append("进度 " + progress + (target.map { "/" + $0 } ?? "")) }
            if let balance { fields.append("余额 " + balance) }
            return fields.joined(separator: "  ·  ")
        }
        var references: String {
            "请求指纹 " + requestRef + (offerRef.map { "   订单指纹 " + $0 } ?? "")
        }
    }
    struct Check: Decodable {
        let name, status, source: String
        let detail, suite, family, reward, balance, reportOrigin: String?
        static let captions = [
            "failure_window": "失败时的页面", "normal_entry_local": "首页入口进入本地提现", "insufficient_no_debit": "余额不足时不扣币",
            "ready_wallet": "充足余额与可用档位", "ad_cancel_no_order": "提交前取消广告，不创建订单",
            "required_field": "拦截空白收款信息", "one_order_one_debit": "重复回调只生成一笔订单和扣款",
            "cancel_preserves_progress": "验证广告取消，进度不变", "day1_ad_1": "首日验证  ·  第 1 次",
            "day1_ad_2": "首日验证  ·  第 2 次", "day1_ad_3": "首日验证  ·  第 3 次",
            "day1_completed": "首日完成后暂停验证", "restart_preserves_order": "进程重启后恢复订单与进度",
            "ledger_opened": "查看扣币记录", "day30_needs_last_ad": "第 30 天仍需最后一次广告",
            "queued": "验证完成后进入排队", "paid_after_restart": "重启后保留模拟支付状态",
            "paid_detail": "查看模拟完成详情", "settings_restored": "恢复原演练设置",
            "normal_entry_restored": "关闭演练后恢复正常入口", "execution": "执行异常", "status": "设备状态",
            "insufficient": "余额不足", "cancel_ad": "取消广告", "required_fields": "必填项校验",
            "lost_submit_receipt": "提交回执丢失", "duplicate_submit_blocked": "拒绝重复提交",
            "account_masked": "收款账号脱敏", "active_order_blocks_other_tiers": "进行中的订单限制其他档位",
            "lost_day_receipt": "日历回执丢失", "replay_first_ad_once": "首条广告重试不重复计数",
            "first_day_only": "首日进度隔离", "last_ad_required": "保留最后一次验证",
            "paid_after_reopen": "重新进入后保留完成状态", "DUPLICATE_CALLBACK": "重复回调",
            "NO_FILL": "无广告填充", "TIMEOUT": "广告超时", "SHOW_FAILED": "展示失败",
            "DELAYED_CALLBACK": "延迟回调", "LOAD_FAILED": "加载失败", "SUCCESS": "广告完成", "CANCEL": "广告取消",
        ]
        var caption: String { Self.captions[name] ?? name }
        let group, condition, progressBefore, progressAfter, progressTarget: String?
        let prerequisites: [String]?
        let prerequisiteOnly, retired: Bool?
        let prerequisiteVisits, reportCount, claimCount: Int?
        var isTaskEntry: Bool {
            ["TEST", "PRODUCTION"].contains(source) && (group != nil || receipts != nil) &&
                name.range(of: #"\A[A-Za-z0-9_]{1,59}\z"#, options: .regularExpression) != nil &&
                status != "NOT_CONFIGURED" && retired != true && name != "LUCKY_BONUS"
        }
        struct DurationGap {
            let name: String
            let seconds, target: Int
            var sample: String { "\(name):\(seconds):\(target)" }
            var label: String {
                func time(_ value: Int) -> String {
                    if value < 60 { return "\(value) 秒" }
                    return "\(value / 60) 分" + (value % 60 == 0 ? "" : " \(value % 60) 秒")
                }
                if name.hasPrefix("HOME_CHARGE_") { return "旧计时已停用，当前无领取资格" }
                return "已累计 \(time(seconds))，距 \(time(target)) 还差 \(time(target - seconds))"
            }
        }

        // Older Debug reports include the next milestone only in the condition. The outer
        // GAME_TIME target is the final tier and must not be used as the first milestone.
        var durationGap: DurationGap? {
            guard isTaskEntry, status == "WAITING" || status == "LISTED",
                  report != true, claim != true, receipts?.isEmpty != false,
                  let seconds = Int(progressAfter ?? progressBefore ?? ""), seconds >= 0,
                  let condition else { return nil }
            let legacy = name.hasPrefix("HOME_CHARGE_")
            if status == "WAITING" {
                // A later locked milestone must never obscure an ad, order or claim problem.
                guard legacy ? detail?.hasPrefix("当前不可执行，GO") == true : detail == "当前没有可领取节点",
                      stages?.contains(where: { $0.stage.hasPrefix("上报") || $0.stage.hasPrefix("领奖") }) != true
                else { return nil }
            } else {
                // V5 "available" can be true for a locked tier because it can record time.
                guard detail == "LOCKED" || detail == "GO" && (legacy || name == "GAME_TIME" && seconds == 0) else { return nil }
            }
            let target: Int
            if name == "GAME_TIME" {
                guard let range = condition.range(of: #"(?<=下一档 )[0-9]{1,4}(?= 秒)"#, options: .regularExpression),
                      let next = Int(condition[range]), next <= 3600 else { return nil }
                target = next
            } else {
                guard let goal = Int(progressTarget ?? ""), [1800, 3600, 5400].contains(goal),
                      (name == "WIFI_CONNECT_\(goal / 60)_MIN" && condition.contains("下一档")) ||
                      (name == "HOME_CHARGE_\(goal / 60)_MIN_REWARD" && condition.contains("旧充电计时已停用"))
                else { return nil }
                target = goal
            }
            guard seconds < target else { return nil }
            return DurationGap(name: name, seconds: seconds, target: target)
        }

        var conditionLines: [String] {
            var lines = [String]()
            if let progressBefore, let progressTarget, progressTarget != "0" {
                let change = progressAfter.flatMap { $0 == progressBefore ? nil : " → " + $0 } ?? ""
                lines.append("进度 " + progressBefore + change + " / " + progressTarget)
            }
            if let prerequisites, !prerequisites.isEmpty { lines.append("前置任务  " + prerequisites.joined(separator: "、")) }
            if let condition { lines.append(condition) }
            if let prerequisiteVisits, prerequisiteVisits > 0 {
                lines.append("作为前置执行 \(prerequisiteVisits) 次  ·  本轮上报 \(reportCount ?? 0) 笔  ·  领奖 \(claimCount ?? 0) 笔")
            }
            return lines
        }
        var copyText: String {
            var lines = [name + "  ·  " + source + "  ·  " + status]
            if name != caption { lines.append(caption) }
            lines += [suite, detail, apiSummary].compactMap { $0 }
            lines += conditionLines
            if let report, let claim {
                lines.append("上报 \(report ? "✓" : "—")  领取 \(claim ? "✓" : "—")  奖励 \(reward ?? "—")  余额 \(balance ?? "—")")
            }
            for receipt in receipts ?? [] { lines += [receipt.summary, receipt.references] }
            if receipts?.isEmpty == true { lines.append("本轮没有收到上报或领奖接口回执") }
            for step in stages ?? [] {
                let refs = [step.offer_id, step.reportRequestId, step.claimRequestId, step.request_id].compactMap { $0 }
                lines.append(([step.ok ? "✓" : "×", step.stage] + refs).joined(separator: "  "))
            }
            return lines.joined(separator: "\n")
        }
        let report, claim: Bool?
        let stages: [Stage]?
        var grade: Int {
            switch status {
            case "LISTED", "CAPTURED": return 4
            case "PASS", "PASSED": return 1
            case "FAIL", "FAILED", "ERROR": return 2
            default: return 3
            }
        }
        let receipts: [Receipt]?
        let currentClaim: Bool?
        var apiSummary: String? {
            if let gap = durationGap { return (status == "WAITING" ? "未发起上报  ·  " : "") + gap.label }
            if isTaskEntry, status == "LISTED", detail == "GET", name.hasPrefix("WIFI_CONNECT_") {
                return "已达标  ·  可单项上报"
            }
            guard receipts != nil, let report, let claim else { return nil }
            if source == "JVM" && reportOrigin == "simulated" {
                if status == "WAITING" { return detail ?? "本地时长未达标" }
                return report && claim ? "模拟上报和领奖通过  ·  \(reward ?? "—") 模拟金币" : "本地模拟未完成"
            }
            if reportOrigin == "recovery_or_prior" {
                return "历史恢复  ·  " + (claim ? "原单领奖 \(reward ?? "—") 金币" : grade == 1 ? "无金币订单" : "未确认领奖")
            }
            if reportOrigin == "unconfirmed" { return "缺少本轮上报回执" }
            if receipts?.contains(where: { $0.action == "claim" && $0.idempotent == true }) == true {
                return "已上报  ·  领奖回执重放"
            }
            if (reportCount ?? 0) > 1 || (claimCount ?? 0) > 1 {
                let earned = reward.map { "  ·  合计 " + $0 + " 金币" } ?? ""
                return "上报 \(reportCount ?? 0) 笔  ·  领奖 \(claimCount ?? 0) 笔" + earned
            }
            let reported = report ? "已上报" : "未确认上报"
            if currentClaim == true { return "\(reported)  ·  已领奖  ·  \(reward ?? "—") 金币" }
            if !report { return reported + "  ·  未领奖" }
            if !claim && grade == 1 { return "已上报  ·  无金币订单" }
            return reported + "  ·  领奖待确认"
        }
        var searchable: String {
            let fields = [name, caption, suite, detail, family, source, reward, apiSummary].compactMap { $0 }
            return (fields + conditionLines + (receipts ?? []).flatMap { [$0.summary, $0.references] }).joined(separator: " ")
        }
    }
    struct Device: Decodable {
        let device: String
        let uid: Int?
        let simulation: Bool?
        let environment, version, android, baseApkSha256: String?
    }
    struct State: Decodable {
        let account: String?
        let test: Bool
        let taskApiRetry, taskQuickCheck: Bool?
    }
    let run: TaskRun?
    let device: Device?
    let state: State?
    let dirty: Bool
    let version: String
    let schema: Int
    let product, packageID, title, created, status, commit: String
    let counts: Counts
    let checks, facts: [Check]
    let elapsed: Double
    let unverified: [String]
    var taskAPI: Bool {
        ["task run once", "task retry unpassed", "task run prepare", "task retry prepareRetry"].contains(title) ||
            title.hasPrefix("task run one:") || title.hasPrefix("task run prep:")
    }

    // Read only from the freshly executed command. Older phone snapshots did not record the plan,
    // so a matching local task-interface report is required to identify them.
    func retryCandidate(history: [QARecord]) -> Retry? {
        guard state?.taskApiRetry == true, let retry = run?.retry, retry.count > 0,
              UUID(uuidString: retry.run)?.uuidString.lowercased() == retry.run else { return nil }
        if taskAPI { return retry.run == run?.run ? retry : nil }
        guard title == "task list list" else { return nil }
        if !retry.legacy { return retry }
        guard let device, let uid = device.uid, let account = state?.account else { return nil }
        return history.contains { item in
            let old = item.report
            return old.taskAPI && old.run?.run == retry.run && old.product == product && old.packageID == packageID &&
                old.device?.device == device.device && old.device?.uid == uid && old.device?.environment == device.environment &&
                old.state?.account == account && old.state?.test == state?.test
        } ? retry : nil
    }

    var showStepsFirst: Bool {
        device == nil && counts.failed == 0 && checks.count == 1 && !facts.isEmpty && title != "acceptance"
    }
    var statusLabel: String {
        switch status {
        case "LISTED": return "已列出"
        case "PARTIAL": return "待验证"
        case "FAIL": return "失败"
        case "PASS": return "通过"
        default: return status
        }
    }
    var label: String {
        let titles = ["acceptance": "整包回归", "withdraw run": "提现全流程", "task run representative": "任务抽测",
                      "ad run all": "广告回调", "scenario run all": "异常恢复", "ui withdraw": "提现页面验收",
                      "ui smoke": "入口检查", "device status": "设备状态", "task list list": "任务清单", "task run once": "任务接口 · 每项一次",
                      "task retry unpassed": "任务接口 · 重试未通过", "task run prepare": "任务接口 · 自动补齐",
                      "task retry prepareRetry": "补齐并重试未通过", "task run ready": "本地模拟 · 任务达标",
                      "task run duration": "本地模拟 · 时长补测", "task run saved": "本地模拟 · 手机保存时长"]
        if let code = run?.singleTask { return "单项上报 · " + code }
        if title.hasPrefix("task run code:") { return "任务 · " + title.dropFirst("task run code:".count) }
        if title.hasPrefix("task run group:") { return "分类 · " + title.dropFirst("task run group:".count) }
        return titles[title] ?? title
    }
    var timestamp: String { String(created.prefix(19)).replacingOccurrences(of: "T", with: " ") }
}

struct QARecord: Identifiable {
    let id: URL
    let report: QAReport
    var imported = false
    static func load(file: URL, product: QAProduct? = nil) -> QARecord? {
        guard file.lastPathComponent == "report.json",
              let info = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink == false,
              let size = info.fileSize, size < 8_000_000, let data = try? Data(contentsOf: file),
              let report = try? JSONDecoder().decode(QAReport.self, from: data),
              report.schema == 1, !report.packageID.isEmpty, !report.product.isEmpty else { return nil }
        if let product, report.product != product.id || report.packageID != product.package { return nil }
        return QARecord(id: file, report: report)
    }

    static func history(root: URL, product: QAProduct) -> [QARecord] {
        let dir = root.appendingPathComponent("outputs/lcqa").appendingPathComponent(product.id)
        let entries = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return entries.sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(45).compactMap { folder in
            let file = folder.appendingPathComponent("report.json")
            guard file.resolvingSymlinksInPath().path.hasPrefix(dir.resolvingSymlinksInPath().path + "/") else { return nil }
            return load(file: file, product: product)
        }
    }
}

enum QAPlan: String, CaseIterable, Identifiable {
    case acceptance = "整包回归", configuration = "配置核对", task = "任务验证", withdrawal = "提现全流程", ad = "广告回调",
         scenario = "异常恢复", taskAPI = "任务接口", ui = "真机页面", preset = "提现预设", nextAd = "下一次广告",
         inspect = "设备状态", server = "服务端任务"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .acceptance: return "checklist"
        case .configuration: return "list.clipboard"
        case .task: return "point.3.connected.trianglepath.dotted"
        case .withdrawal: return "creditcard"
        case .ad: return "play.rectangle"
        case .scenario: return "arrow.triangle.2.circlepath"
        case .taskAPI: return "arrow.up.arrow.down.circle"
        case .ui: return "iphone"
        case .preset: return "calendar"
        case .nextAd: return "forward.end"
        case .inspect: return "waveform.path.ecg"
        case .server: return "network"
        }
    }
    var onDevice: Bool { [.taskAPI, .ui, .preset, .nextAd, .inspect, .server].contains(self) }
    var options: [(String, String)] {
        switch self {
        case .configuration: return []
        case .taskAPI: return [("once", "每个任务一次")]
        case .task, .server:
            let base = [("list", "列出任务"), ("representative", "每类选一项"), ("code", "指定任务"),
                        ("game", "游戏任务"), ("energy", "能量任务"), ("node", "节点任务"),
                        ("daily", "每日任务"), ("today", "今日任务"), ("reward", "其他奖励"), ("all", "全部任务")]
            return self == .server ? base + [("retry", "仅重试失败项")] : base + [("ready", "模拟任务达标（含时长）")]
        case .ad, .nextAd:
            return [(self == .ad ? "all" : "clear", self == .ad ? "全部 8 种结果" : "清除预设")] +
                [("success", "完成"), ("cancel", "取消"), ("no_fill", "无填充"), ("timeout", "超时"),
                 ("load_failed", "加载失败"), ("show_failed", "展示失败"), ("duplicate_callback", "重复回调"),
                 ("delayed_callback", "延迟回调")]
        case .scenario:
            return [("all", "全部 6 类异常"), ("claim_response_lost", "领奖响应丢失"), ("report_timeout", "上报超时"),
                    ("duplicate_claim", "重复领取"), ("process_restart", "进程重建"), ("offer_expired", "报价过期"),
                    ("wallet_refresh_failed", "钱包刷新失败")]
        case .ui: return [("smoke", "快速入口检查"), ("withdraw", "完整提现交互")]
        case .preset: return [("ready", "充足余额"), ("insufficient", "余额不足"), ("verifying", "验证日历"),
                              ("queued", "排队中"), ("paid", "已完成"), ("restore", "恢复原设置")]
        case .inspect: return [("status", "读取状态"), ("stop", "停止后续自检")]
        case .withdrawal: return [("local", "本机离线"), ("device", "手机后台")]
        case .acceptance: return [("local", "当前产品"), ("all", "全部产品")]
        }
    }

    func arguments(_ value: String, code: String, day: Int) -> [String] {
        switch self {
        case .configuration: return []
        case .acceptance: return ["acceptance"]
        case .taskAPI: return value == "list" ? ["task", "list"] : ["task", "run", "--once-per-task"]
        case .withdrawal: return ["withdraw", "run", "--full", "--mode", value]
        case .ad: return ["ad", "run", value]
        case .scenario: return ["scenario", "run", value]
        case .ui: return ["ui", value]
        case .inspect: return ["device", value]
        case .nextAd: return ["ad", "next", value]
        case .preset: return value == "restore" ? ["withdraw", "restore"] :
            ["withdraw", "preset", value] + (value == "verifying" ? ["--day", String(day)] : [])
        case .task, .server:
            switch value {
            case "list": return ["task", "list"]
            case "retry": return ["task", "retry", "--failed"]
            case "ready": return ["task", "run", "--simulate-ready"]
            case "code": return ["task", "run", code]
            case "representative", "all": return ["task", "run", "--" + value]
            default: return ["task", "run", "--group", value]
            }
        }
    }
}

/// Only a fresh device/status or task/list result may provide a write target. Never use an imported report.
struct QATaskScope: Equatable {
    let target: ProjectTarget
    let test: Bool
    let account: String
    var label: String { test ? "测试服" : "正式服" }
    var mode: String { test ? "test" : "production" }
}

struct QATaskApproval: Equatable {
    let scope: QATaskScope
    let task: [String]
    let registerAds: Bool
    let retry: QAReport.Retry?
    var singleCode: String? = nil
    var withPrerequisites = false
    var flags: [String] {
        ["--mode", scope.mode, "--account", scope.account, "--confirm-write"] +
            (registerAds ? ["--register-simulated-ads"] : []) + (withPrerequisites ? ["--with-prerequisites"] : [])
    }
}

@MainActor final class QAWorkspace: ObservableObject {
    @Published var root: URL?
    @Published var products: [QAProduct] = []
    @Published var productID = ""
    @Published var history: [QARecord] = []
    @Published var selection: URL?
    @Published private(set) var lastTaskList: URL?
    private var durationSources = [URL: URL]()
    var durationOrigin: URL? { selection.flatMap { durationSources[$0] } }
    @Published var busy = false
    @Published var message = ""
    @Published var error: String?
    @Published var progress: Double?
    @Published var plan = QAPlan.acceptance
    @Published var option = "local"
    @Published var code = "TEN_CHESTS"
    @Published var day = 30
    @Published var taskScope: QATaskScope? {
        didSet {
            if oldValue != taskScope {
                retry = nil
                retrySupported = nil
                quickSupported = nil
                listedDevice = nil
                liveCodes = []
                withPrerequisites = false
                simulationEnabled = nil
                registerAds = false
            }
        }
    }
    @Published private(set) var retry: QAReport.Retry?
    @Published private(set) var retrySupported: Bool?
    @Published private(set) var simulationEnabled: Bool?
    @Published var registerAds = false
    @Published var withPrerequisites = false
    @Published private(set) var quickSupported: Bool?
    private var liveCodes = Set<String>()
    private var listedDevice: String?
    private var loadID = UUID()
    private var operation: Task<Void, Never>?
    @Published var stopCommand: BuildProcessRunner.Command?
    var current: QARecord? { history.first { $0.id == selection } }
    func preview(_ name: String, in folder: URL) -> URL? {
        guard name.range(of: #"^[0-9]+-[a-zA-Z0-9_]+\.png$"#, options: .regularExpression) != nil else { return nil }
        let file = folder.appendingPathComponent(name)
        guard let info = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]),
              info.isSymbolicLink == false, info.isRegularFile == true,
              let size = info.fileSize, size < 1_000_000 else { return nil }
        return file
    }
    var product: QAProduct? { products.first { $0.id == productID } }
    var deviceRequired: Bool { plan.onDevice || (plan == .withdrawal && option == "device") }
    var serverPlan: Bool { plan == .server || plan == .taskAPI }
    var serverWrite: Bool { serverPlan && option != "list" }

    func approval(for target: ProjectTarget?, retryOnly: Bool = false, singleCode: String? = nil) -> QATaskApproval? {
        guard serverWrite, let scope = taskScope, target == scope.target,
              scope.target.packageID == product?.package, !scope.account.isEmpty else { return nil }
        let prepare = plan == .taskAPI && withPrerequisites
        guard !prepare || quickSupported == true else { return nil }
        if let code = singleCode {
            guard !retryOnly, plan == .taskAPI, quickSupported == true, liveCodes.contains(code),
                  let current, !current.imported, current.report.product == productID,
                  current.report.packageID == scope.target.packageID,
                  current.report.state?.account == scope.account, current.report.state?.test == scope.test,
                  current.report.device?.environment == scope.mode,
                  current.report.device?.uid == scope.target.uid, current.report.device?.device == listedDevice,
                  current.report.checks.contains(where: { $0.name == code && $0.isTaskEntry }) else { return nil }
            return QATaskApproval(scope: scope, task: ["task", "run", code, "--single"], registerAds: registerAds,
                                  retry: nil, singleCode: code, withPrerequisites: prepare)
        }
        if retryOnly {
            guard plan == .taskAPI, let retry else { return nil }
            if let report = current?.report, report.taskAPI && report.run?.run != retry.run { return nil }
            return QATaskApproval(scope: scope, task: ["task", "retry", "--unpassed", "--run-id", retry.run],
                                  registerAds: registerAds, retry: retry, withPrerequisites: prepare)
        }
        return QATaskApproval(scope: scope, task: plan.arguments(option, code: code, day: day),
                              registerAds: registerAds, retry: nil, withPrerequisites: prepare)
    }

    func configure(_ url: URL, package: String?) {
        guard !busy else { return }
        let candidates = QAProduct.load(url)
        guard !candidates.isEmpty, FileManager.default.isExecutableFile(atPath: url.appendingPathComponent("lcqa").path) else {
            error = "请选择包含 lcqa 和 products 的项目目录。"
            return
        }
        taskScope = nil
        lastTaskList = nil
        durationSources.removeAll()
        root = url
        products = candidates
        productID = candidates.first { $0.package == package }?.id ?? candidates[0].id
        error = nil
        refresh()
    }

    func openReport(_ file: URL) {
        guard !busy else { return }
        let key = UUID()
        loadID = key
        Task {
            let record = await Task.detached(priority: .utility) { QARecord.load(file: file) }.value
            guard key == loadID else { return }
            guard var record else { error = "无法读取报告，请选择 lcqa 生成的 report.json。"; return }
            error = nil
            record.imported = true
            message = "正在查看外部报告 · " + record.report.product + "，左侧为下次运行设置"
            history.removeAll { $0.id == record.id }
            history.insert(record, at: 0)
            selection = record.id
        }
    }

    func choose(_ value: QAPlan) {
        plan = value
        option = value.options.first?.0 ?? ""
        withPrerequisites = false
        registerAds = false
    }

    func refresh(focus: URL? = nil) {
        guard let root, let product else { return }
        let key = UUID()
        loadID = key
        Task {
            let reports = await Task.detached(priority: .utility) { QARecord.history(root: root, product: product) }.value
            guard key == loadID else { return }
            history = reports
            selection = focus ?? reports.first?.id
            if focus != nil && current == nil { error = "本轮报告未找到或解析失败，请检查报告目录。" }
        }
    }

    var pendingDurations: [QAReport.Check.DurationGap] {
        guard let current, !current.imported, current.report.product == productID,
              current.report.packageID == product?.package else { return [] }
        var seen = Set<String>()
        return current.report.checks.compactMap(\.durationGap).filter { seen.insert($0.name).inserted }
    }

    func simulateDurations(only code: String? = nil, build: LocalBuildProject?) {
        let selected = pendingDurations.filter { code == nil || $0.name == code }
        guard !busy, !selected.isEmpty else { return }
        choose(.task)
        option = "ready"
        run(target: nil, build: build, durationSamples: selected)
    }

    func verifySavedDurations(_ snapshot: QALocalDurations, only code: String?, build: LocalBuildProject?) {
        let samples = snapshot.saved.filter { code == nil || $0.code == code }.compactMap(\.sample)
        guard !busy, !samples.isEmpty, product?.package == snapshot.packageID, productID == snapshot.product else { return }
        choose(.task)
        option = "ready"
        run(target: nil, build: build, durationSamples: samples, useSavedSeconds: true)
    }

    func run(target: ProjectTarget?, build: LocalBuildProject?, confirmed: QATaskApproval? = nil,
             readListOnly: Bool = false, durationSamples: [QAReport.Check.DurationGap] = [], useSavedSeconds: Bool = false) {
        guard let root, let product, !busy, plan.options.contains(where: { $0.0 == option }) else { return }
        guard !readListOnly || serverPlan else { return }
        let origin = durationSamples.isEmpty || (useSavedSeconds && current?.report.device == nil) ? nil : selection
        let selected = readListOnly ? "list" : option
        let all = plan == .acceptance && selected == "all"
        let writing = serverWrite && !readListOnly
        let taskAPIWrite = writing && plan == .taskAPI
        var args = ["--json", "--product", all ? "all" : product.id]
        if deviceRequired {
            guard let target, target.packageID == product.package else { error = "请在窗口顶部选择该产品的 Debug 包。"; return }
            args += ["--adb", target.adb, "--serial", target.serial, "--uid", String(target.uid)]
        }
        let readingScope = (plan == .inspect && selected == "status") || (serverPlan && selected == "list")
        if !durationSamples.isEmpty {
            guard plan == .task, option == "ready", target == nil, confirmed == nil, !readListOnly else { return }
            args = ["task", "run", useSavedSeconds ? "--local-duration" : "--simulate-duration", durationSamples.map(\.sample).joined(separator: ",")] + args
        } else if writing {
            guard let confirmed, confirmed == approval(for: target, retryOnly: confirmed.retry != nil, singleCode: confirmed.singleCode) else {
                error = "请先读取当前手机的任务清单，再确认环境和账号。"
                return
            }
            if confirmed.singleCode != nil && current?.report.run?.singleTask == nil {
                lastTaskList = selection
            } else if confirmed.singleCode == nil { lastTaskList = nil }
            args = confirmed.task + args + confirmed.flags
            retry = nil
        } else {
            args = plan.arguments(selected, code: code, day: day) + args
            if serverPlan { args += ["--mode", "device"] }
        }
        if readingScope { taskScope = nil; registerAds = false }
        var env = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
        if let build, build.root == root, !build.javaHome.isEmpty {
            env["JAVA_HOME"] = build.javaHome
            env["ANDROID_HOME"] = build.sdkRoot
        }
        let command = BuildProcessRunner.Command(executable: root.appendingPathComponent("lcqa").path,
            arguments: args, directory: root, environment: env, timeout: all ? 3900 : 1000)
        error = nil
        progress = nil
        busy = true
        loadID = UUID()
        selection = nil
        message = durationSamples.isEmpty ? "准备运行 " + plan.rawValue : "正在本机模拟时长上报和领奖"
        operation = Task { [self] in
            defer { busy = false; operation = nil; stopCommand = nil }
            do {
                let result = try await BuildProcessRunner().run(command) { [weak self] text in
                    Task { @MainActor [weak self] in
                        guard let self, self.busy else { return }
                        for e in Self.events(text) where e.event == "progress" {
                            if let run = e.run, let target, UUID(uuidString: run) != nil {
                                var cancel = command
                                cancel.arguments = ["device", "stop", "--run-id", run, "--product", product.id, "--json",
                                                    "--adb", target.adb, "--serial", target.serial, "--uid", String(target.uid)]
                                self.stopCommand = cancel
                            }
                            let step = e.message.components(separatedBy: " · ").last ?? ""
                            self.message = QAReport.Check.captions[step].map { product.name + " · " + $0 } ?? e.message
                            self.progress = (e.total ?? 0) > 0 ? Double(e.done ?? 0) / Double(e.total!) : nil
                        }
                    }
                }
                let reports = Self.events(result.output).filter { $0.event == "report" }
                let path = reports.compactMap(\.path).map { URL(fileURLWithPath: $0) }
                    .first { $0.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == product.id }
                guard let path else { error = "没有收到测试报告，请检查项目目录、Python 3、JDK 和设备连接。"; return }
                let expected = all ? products : [product]
                let paths = Set(reports.compactMap(\.path).map { URL(fileURLWithPath: $0).standardizedFileURL })
                let valid = await Task.detached {
                    expected.count == paths.count && expected.allSatisfy { selected in
                        QARecord.history(root: root, product: selected).contains { paths.contains($0.id.standardizedFileURL) }
                    }
                }.value
                guard valid else { error = "本轮报告不完整或包身份不匹配，未显示旧结果。"; return }
                if let target, readingScope || taskAPIWrite {
                    let (report, candidate) = await Task.detached {
                        let report = QARecord.load(file: path, product: product)?.report
                        let local = report?.run?.retry?.legacy == true ? QARecord.history(root: root, product: product) : []
                        return (report, report?.retryCandidate(history: local))
                    }.value
                    if let state = report?.state, let account = state.account, !account.isEmpty,
                       report?.device?.environment == (state.test ? "test" : "production") {
                        let scope = QATaskScope(target: target, test: state.test, account: account)
                        if readingScope && (result.status == 0 || (report?.status == "PARTIAL" && candidate != nil)) {
                            taskScope = scope
                        }
                        if scope == taskScope {
                            simulationEnabled = report?.device?.simulation
                            retrySupported = state.taskApiRetry
                            quickSupported = state.taskQuickCheck == true
                            if readingScope, let report, report.title == "task list list" {
                                listedDevice = report.device?.device
                                liveCodes = Set(report.checks.filter(\.isTaskEntry).map(\.name))
                            }
                            retry = candidate
                        }
                    }
                }
                if all {
                    message = reports.map { event in
                        let name = URL(fileURLWithPath: event.path ?? "").deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                        return name + " " + (event.status ?? "")
                    }.joined(separator: "  ·  ")
                } else { message = "" }
                if let origin { durationSources[path] = origin }
                refresh(focus: path)
                if taskAPIWrite && reports.first?.status == "PARTIAL", let retry {
                    message = "还有 \(retry.count) 项待验证，可展开查看前置条件和回执。"
                } else if useSavedSeconds && result.status == 2 && reports.first?.status == "PARTIAL" {
                    message = "有本地时长未达标，已保留输入值并跳过对应的上报和领奖。"
                } else if result.status != 0 {
                    error = "本轮有失败或未完成项，请查看结果。" + (all ? " " + message : "")
                }
            } catch is CancellationError { message = "已取消本机运行" }
            catch { self.error = error.localizedDescription }
        }
    }

    func stopDevice() {
        guard let command = stopCommand else { return }
        stopCommand = nil
        message = "正在停止后续任务，等待原订单处理完毕…"
        Task {
            let result = try? await BuildProcessRunner().run(command) { _ in }
            if busy && result?.status != 0 { error = "手机未确认停止，请检查设备状态。" }
        }
    }

    func cancelLocal() { if !deviceRequired { operation?.cancel() } }
    struct Event: Decodable {
        let event, message: String
        let path, status, run: String?
        let done, total: Int?
    }
    nonisolated static func events(_ text: String) -> [Event] {
        text.split(whereSeparator: \.isNewline).compactMap { try? JSONDecoder().decode(Event.self, from: Data($0.utf8)) }
    }
}
