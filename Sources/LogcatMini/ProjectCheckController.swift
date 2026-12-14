import Foundation
import LogcatCore

@MainActor final class ProjectCheckController: ObservableObject {
    struct Event: Identifiable {
        let id = UUID()
        let date = Date()
        let message: String
        let failed: Bool
    }
    @Published private(set) var state: ProjectSnapshot?
    @Published private(set) var lastKnown: ProjectSnapshot?
    @Published private(set) var phoneTool: ProjectPhoneTool?
    private var openedToolID: String?
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @Published private(set) var incompatible = false
    @Published private(set) var events: [Event] = []
    @Published private(set) var note = ""
    @Published private(set) var updated: Date?
    private let bridge: ProjectBridge
    private var work: Task<Void, Never>?
    private var poll: Task<Void, Never>?
    private var ticket = UUID()
    private var waitingForConfirmation = false
    private var misses = 0

    init(bridge: ProjectBridge) { self.bridge = bridge }

    func close() {
        ticket = UUID()
        work?.cancel()
        poll?.cancel()
        work = nil
        poll = nil
        busy = false
        state = nil
        lastKnown = nil
        phoneTool = nil
        openedToolID = nil
        note = ""
        error = nil
        updated = nil
        incompatible = false
        waitingForConfirmation = false
        misses = 0
        events = []
    }

    func confirming(_ active: Bool) {
        waitingForConfirmation = active
        if active {
            poll?.cancel()
            if !busy, work != nil {
                ticket = UUID()
                work?.cancel()
                work = nil
            }
        } else if work == nil && (state != nil || misses > 0) {
            schedulePoll()
        }
    }

    func refresh(launch: Bool = false) {
        request(action: nil, launch: launch)
    }

    var canResumeTool: Bool {
        state?.verifiedTool != nil && openedToolID != nil && state?.toolID == openedToolID
    }

    func showCurrentDialog() {
        guard !busy, canResumeTool else { return }
        phoneTool = nil
        request(action: nil, resumeTool: true)
    }

    func dismissTool() {
        phoneTool = nil
        refresh()
    }

    func apply(_ action: String, value: String = "", revision: String) {
        confirming(false)
        guard state?.revision == revision, state?.allows(action, value: value) == true else {
            error = "状态已变化，请刷新后重新选择。"
            return
        }
        request(action: action, value: value)
    }

    private func request(action: String?, value: String = "", launch: Bool = false, polling: Bool = false,
                         resumeTool: Bool = false) {
        guard !busy, !waitingForConfirmation else { return }
        // A click takes priority over a silent read. Only a read may be interrupted.
        if polling && work != nil { return }
        work?.cancel()
        poll?.cancel()
        if !polling {
            busy = true
            error = nil
            note = ""
        }
        let id = UUID()
        ticket = id
        let previous = state
        work = Task { [weak self, bridge] in
            do {
                try Task.checkCancellation()
                if launch { try await bridge.launch() }
                let tool = action.flatMap(ProjectPhoneTool.init(rawValue:))
                if let action, var previous {
                    if tool != nil, previous.screen != "ProductSettingsActivity" {
                        try await bridge.perform("settingsPage", value: "", snapshot: previous)
                        let ready = try await Self.fetch(bridge, transition: true, action: "settingsPage")
                        guard ready.screen == "ProductSettingsActivity", ready.sharesToolScope(with: previous),
                              ready.allows(action) else {
                            throw ADBError.failed("手机页面或账号已变化，未打开工具。")
                        }
                        previous = ready
                    }
                    try Task.checkCancellation()
                    try await bridge.perform(action, value: value, snapshot: previous)
                }
                let transition = launch || tool != nil || ["open", "exit", "settingsPage", "language", "scenario"].contains(action ?? "")
                let current = try await Self.fetch(bridge, transition: transition, action: action)
                guard let self, self.ticket == id, !Task.isCancelled else { return }
                self.state = current
                self.lastKnown = nil
                self.updated = Date()
                self.busy = false
                self.work = nil
                self.incompatible = false
                if !self.canResumeTool || previous?.sharesToolScope(with: current) != true {
                    self.phoneTool = nil
                    self.openedToolID = nil
                } else if resumeTool { self.phoneTool = current.verifiedTool }
                self.misses = 0
                if previous == nil {
                    self.error = nil
                    self.record("已连接 · " + (current.test ? "测试服" : "正式服") + " · " + current.pageName)
                }
                if let action {
                    if let problem = Self.mismatch(current, action, value, previous: previous) {
                        self.error = problem
                        self.record(problem, failed: true)
                    } else {
                        if let tool {
                            self.openedToolID = current.toolID
                            self.phoneTool = tool
                            self.note = "已打开" + tool.title
                            self.record(self.note)
                        } else {
                            self.note = Self.receipt(action)
                            self.record(Self.change(from: previous, to: current) ?? self.note)
                        }
                    }
                } else if let change = Self.change(from: previous, to: current) {
                    self.note = ""
                    self.record("手机 · " + change)
                }
                self.schedulePoll()
            } catch {
                guard let self, self.ticket == id, !Task.isCancelled else { return }
                self.busy = false
                self.work = nil
                self.state = nil
                self.phoneTool = nil
                self.misses += 1
                self.incompatible = (error as? ProjectConnectionIssue).map { $0 != .inactive } ?? false
                self.lastKnown = self.incompatible ? nil : previous ?? self.lastKnown
                self.note = ""
                self.error = error.localizedDescription + (action == nil ? "" : " 操作不会重发，请核对结果。")
                if action != nil || previous != nil { self.record(self.error ?? "", failed: true) }
                self.schedulePoll()
            }
        }
    }

    private func schedulePoll() {
        poll?.cancel()
        guard !waitingForConfirmation, !incompatible else { return }
        let checking = state?.check?.running == true || state?.check?.restoring == true
        // Older Debug builds rotate the write token on every read.
        guard state == nil || state?.stableReads == true || checking else { return }
        let milliseconds = phoneTool != nil ? 350 : checking ? 1_000 : (misses > 2 ? 6_000 : 2_000)
        poll = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000) } catch { return }
            self?.request(action: nil, polling: true)
        }
    }

    private func record(_ message: String, failed: Bool = false) {
        events.insert(Event(message: message, failed: failed), at: 0)
        if events.count > 30 { events.removeLast() }
    }

    private static func change(from old: ProjectSnapshot?, to new: ProjectSnapshot) -> String? {
        guard let old else { return nil }
        var changes: [String] = []
        if old.test != new.test { changes.append(new.test ? "已切到测试服" : "已切到正式服") }
        if let before = old.wallet, let after = new.wallet, before.local != after.local {
            changes.append(after.local == nil ? "已恢复服务端余额显示" : "已更新本地测试余额")
        }
        if old.pageName != new.pageName { changes.append(new.pageName) }
        for c in new.controls where old.controls.first(where: { $0.id == c.id })?.value != c.value {
            let label = c.options.first { $0.id == c.value }?.title ??
                (c.value == "on" ? "开" : c.value == "off" ? "关" : c.value)
            changes.append(c.title + " " + label)
        }
        return changes.isEmpty ? nil : changes.joined(separator: " · ")
    }

    // Re-read only. Resuming a page or changing locale may briefly leave no resumed Activity.
    private static func fetch(_ bridge: ProjectBridge, transition: Bool, action: String?) async throws -> ProjectSnapshot {
        if transition {
            for delay in [300, 500, 800] {
                try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                if let s = try? await bridge.read(), (action != "open" || s.onPage),
                   (action != "settingsPage" || s.screen == "ProductSettingsActivity" && s.occupied != true),
                   (action.flatMap(ProjectPhoneTool.init(rawValue:)) == nil || s.verifiedTool?.rawValue == action),
                   (action != "exit" || !s.onPage) { return s }
            }
        }
        return try await bridge.read()
    }

    static func mismatch(_ state: ProjectSnapshot, _ action: String, _ value: String,
                         previous: ProjectSnapshot? = nil) -> String? {
        if let previous {
            if action == "test" || action == "production" {
                if let target = previous.targetHost, target != state.host { return "手机接口地址与预期不同，请核对当前环境。" }
            } else if previous.test != state.test || previous.host != state.host || previous.product != state.product {
                return "手机应用或接口环境已变化，请核对操作结果。"
            }
            if ProjectPhoneTool(rawValue: action) != nil && !previous.sharesToolScope(with: state) {
                return "工具所属的手机会话已变化，请重新选择。"
            }
        }
        func matches(_ id: String, _ expected: String) -> Bool {
            state.controls.first(where: { $0.id == id })?.value == expected
        }
        let valid: Bool
        switch action {
        case "test": valid = state.test
        case "production": valid = !state.test
        case "open": valid = state.onPage
        case "settingsPage": valid = state.screen == "ProductSettingsActivity"
        case "inspectBalance": valid = state.wallet?.inspected == true
        case "setBalance": valid = state.wallet?.local == value
        case "clearBalance": valid = state.wallet != nil && state.wallet?.local == nil
        case "buildType": valid = matches("buildType", value)
        case "adjustPage", "cloudConfig", "cloudCommand", "resetDialog": valid = state.verifiedTool?.rawValue == action
        case "exit": valid = !state.onPage
        case "scenario", "language":
            let country = state.controls.first { $0.id == "language" }?.options.first { $0.id == value }?.country
            valid = matches("language", value) && country.map { matches("country", $0) } == true &&
                    (action == "language" || matches("verbose", "on") && matches("ads", "on"))
        case "start", "retry", "stop": return nil
        default: valid = matches(action, value)
        }
        return valid ? nil : "手机回读结果与预期不同，请核对当前设置。"
    }

    private static func receipt(_ action: String) -> String {
        switch action {
        case "start", "retry": return "自检指令已送达，以手机返回的进度和回执为准。"
        case "stop": return "已请求停止，已受理的订单仍会按原流程处理。"
        case "test", "production": return "已切换接口环境。请重新进入需验证的业务页面。"
        case "open": return "已打开手机自检页，未启动新任务。"
        case "settingsPage": return "已打开手机调试设置。"
        case "inspectBalance": return "已读取手机本地缓存。"
        case "setBalance": return "已修改本地显示，不改变服务端余额或提现资格。"
        case "clearBalance": return "已恢复服务端余额显示。"
        case "buildType": return "已更新 Build Type，请以当前接口地址为准。"
        case "capture": return "返回或重新进入游戏页面后生效。"
        case "exit": return "已返回应用。"
        default: return "已回读手机设置。"
        }
    }
}

extension ProjectSnapshot {
    var pageName: String {
        if onPage { return covered ? "任务自检（后台）" : "任务自检" }
        if screen == "ProductSettingsActivity" { return "调试设置" }
        if screen == "MmpRegistrationProbeActivity" { return "Adjust 测试" }
        if screen == "MainActivity" { return "应用首页" }
        return screen ?? "应用前台"
    }
}
