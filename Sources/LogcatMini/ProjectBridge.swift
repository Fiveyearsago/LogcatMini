import Foundation
import CryptoKit
import LogcatCore

struct ProjectTarget: Hashable {
    let adb: String
    let serial: String
    let packageID: String
    let uid: Int
    var user: String { String(uid / 100_000) }

    init?(adb: String, serial: String, package: AndroidPackage) {
        guard !serial.isEmpty, !adb.isEmpty, let id = Int(package.uid), id > 0, id <= Int32.max,
              package.id.utf8.count <= 255,
              package.id.range(of: #"^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+\z"#,
                               options: .regularExpression) != nil else { return nil }
        self.adb = adb
        self.serial = serial
        packageID = package.id
        uid = id
    }
}

struct ProjectSnapshot: Decodable {
    struct Wallet: Decodable {
        let local, cached: String?
        let inspected: Bool

        // Same decimal grammar as IncentiveTestBalanceStore, with no floating-point rounding.
        static func normalized(_ raw: String) -> String? {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.range(of: #"^[0-9]{1,18}(\.[0-9]{1,8})?\z"#, options: .regularExpression) != nil else { return nil }
            let parts = value.split(separator: ".")
            let whole = parts[0].drop(while: { $0 == "0" })
            var fraction = parts.count == 2 ? String(parts[1]) : ""
            while fraction.last == "0" { fraction.removeLast() }
            return (whole.isEmpty ? "0" : String(whole)) + (fraction.isEmpty ? "" : "." + fraction)
        }
    }
    struct Option: Decodable, Identifiable {
        let id, title: String
        let country: String?
    }
    struct Control: Decodable, Identifiable {
        let id, title, value: String
        let options: [Option]
    }
    struct Row: Decodable {
        let code, name, status, label, reward, balance: String
        let report, claim: Bool
        let failedStage: String?
    }
    struct Check: Decodable {
        let running, restoring, balanceError, historyError, initializationFailed: Bool
        let before, after: String
        let count, passed, failed: Int
        let rows: [Row]
    }
    let version, uid: Int
    let packageID, product, versionName, channel, account, host, revision: String
    let appName, screen, targetHost: String?
    let beylaID: String?
    let stableReads: Bool?
    let shortcuts: [String]?
    let occupied: Bool?
    let toolScope, toolID, activeTool: String?
    let wallet: Wallet?

    var verifiedTool: ProjectPhoneTool? {
        guard !onPage, !covered, occupied == true, let toolScope, UUID(uuidString: toolScope) != nil,
              let toolID, UUID(uuidString: toolID) != nil, let activeTool, shortcuts?.contains(activeTool) == true,
              let tool = ProjectPhoneTool(rawValue: activeTool),
              screen == (tool == .adjustPage ? "MmpRegistrationProbeActivity" : "ProductSettingsActivity") else { return nil }
        return tool
    }
    let test, onPage, covered: Bool
    let controls: [Control]
    let allowed: [String]
    let check: Check?

    var needsProductionUpdate: Bool {
        !test && allows("test") && !allowed.contains("settings") && !allowed.contains("open")
    }

    func sharesToolScope(with other: ProjectSnapshot) -> Bool {
        test == other.test && host == other.host && product == other.product &&
            toolScope != nil && toolScope == other.toolScope
    }

    func allows(_ action: String, value: String = "") -> Bool {
        if occupied == true { return false }
        if covered && action != "stop" { return false }
        if action == "settingsPage" { return !onPage && allowed.contains(action) && value.isEmpty }
        if action == "test" || action == "production" {
            return !onPage && value.isEmpty && allowed.contains(action) && (action == "production") == test
        }
        if ["inspectBalance", "setBalance", "clearBalance"].contains(action) {
            guard !onPage, wallet != nil, allowed.contains(action) else { return false }
            return action == "setBalance" ? Wallet.normalized(value) == value : value.isEmpty
        }
        if ProjectPhoneTool(rawValue: action) != nil {
            return !onPage && toolScope.flatMap(UUID.init(uuidString:)) != nil && shortcuts?.contains(action) == true &&
                allowed.contains(action) && value.isEmpty
        }
        if action == "scenario" {
            return !onPage && allowed.contains(action) && value != "auto" && allows("language", value: value)
        }
        if ["open", "start", "retry", "stop", "exit"].contains(action) {
            guard allowed.contains(action), value.isEmpty else { return false }
            if action == "open" { return !onPage }
            guard onPage, let check, !check.restoring else { return false }
            if action == "retry" && !check.rows.contains(where: { $0.status == "FAILED" }) { return false }
            return action == "stop" ? check.running : !check.running
        }
        guard !onPage, allowed.contains("settings"),
              let setting = controls.first(where: { $0.id == action }) else { return false }
        if action == "buildType" && !["dev", "alpha", "release", "debug", "wtest"].contains(value) { return false }
        guard ["ads", "verbose", "file", "language", "country", "capture", "buildType"].contains(action) else { return false }
        return setting.options.isEmpty ? ["on", "off"].contains(value) : setting.options.contains { $0.id == value }
    }

    static func parse(_ data: Data, for target: ProjectTarget) throws -> ProjectSnapshot {
        guard let s = try? JSONDecoder().decode(Self.self, from: data),
              s.version == 1, s.packageID == target.packageID, s.uid == target.uid,
              UUID(uuidString: s.revision) != nil, !s.host.isEmpty, !s.product.isEmpty,
              s.wallet?.local.map({ Wallet.normalized($0) == $0 }) ?? true,
              s.controls.count <= 60, Set(s.controls.map(\.id)).count == s.controls.count,
              s.controls.allSatisfy({ control in
                  !control.id.isEmpty && !control.title.isEmpty && control.options.count <= 300 &&
                  Set(control.options.map(\.id)).count == control.options.count &&
                  (!control.options.isEmpty || ["on", "off"].contains(control.value))
              }), s.onPage || s.check == nil, (s.check?.rows.count ?? 0) <= 256 else {
            throw ADBError.failed("项目验证版本或应用身份不匹配，请重新选择设备和应用。")
        }
        return s
    }
}

enum ProjectConnectionIssue: LocalizedError {
    case notDebuggable, missingBridge, changedUID, inactive

    var errorDescription: String? {
        switch self {
        case .notDebuggable: return "当前安装包不允许 ADB 调试。请在这台手机上运行对应的 Debug 包。"
        case .missingBridge: return "这个 Debug 包未接入项目验证。请重新编译并安装包含验证服务的版本。"
        case .changedUID: return "安装包已变化，请更新应用列表后重新选择。"
        case .inactive: return "已识别验证服务。请启动应用并保持在手机前台。"
        }
    }
}

struct ProjectBridge {
    struct Request: Encodable {
        let version = 1
        let packageID: String
        let uid: Int
        let action, value, revision: String
        let includeBeylaID: Bool?
    }

    struct Endpoint {
        let socket: String
        let key: SymmetricKey

        init(_ value: String) throws {
            let parts = value.split(separator: " ")
            guard parts.count == 2, parts[0].hasPrefix("lcm_"), parts[0].count == 40,
                  UUID(uuidString: String(parts[0].dropFirst(4))) != nil,
                  parts[1].count == 72, UUID(uuidString: String(parts[1].prefix(36))) != nil,
                  UUID(uuidString: String(parts[1].suffix(36))) != nil else {
                throw ADBError.failed("未找到验证服务。请在手机前台打开已接入的 Debug 包。")
            }
            socket = String(parts[0])
            key = SymmetricKey(data: Data(parts[1].utf8))
        }
    }

    let target: ProjectTarget
    private let adb: ([String]) async throws -> String
    private let exchange: (UInt16, Endpoint, Data) throws -> Data

    init(target: ProjectTarget, adb: (([String]) async throws -> String)? = nil,
         exchange: @escaping (UInt16, Endpoint, Data) throws -> Data = ProjectBridge.exchange) {
        self.target = target
        self.adb = adb ?? { args in
            try await ADB.run(path: target.adb, arguments: ["-s", target.serial] + args, timeout: 8)
        }
        self.exchange = exchange
    }

    private func verifyUser() async throws {
        try Task.checkCancellation()
        guard try await adb(["shell", "am", "get-current-user"]) == target.user else {
            throw ADBError.failed("手机用户已切换，请刷新应用列表。")
        }
        try Task.checkCancellation()
    }

    private var runAs: [String] {
        ["shell", "run-as", target.packageID] + (target.user == "0" ? [] : ["--user", target.user])
    }

    private func verifyInstallation() async throws {
        let uid: String
        do {
            uid = try await adb(runAs + ["id", "-u"])
        } catch {
            let message = error.localizedDescription.lowercased()
            if message.contains("not debuggable") || message.contains("permission denied") {
                throw ProjectConnectionIssue.notDebuggable
            }
            throw ADBError.failed("未能读取安装信息，请检查 ADB 连接。")
        }
        guard Int(uid) != nil else { throw ProjectConnectionIssue.notDebuggable }
        guard uid == String(target.uid) else { throw ProjectConnectionIssue.changedUID }
        let authority = target.packageID + ".logcatmini.debug"
        guard let providers = try? await adb(["shell", "dumpsys", "package", target.packageID]),
              !providers.isEmpty else { throw ADBError.failed("未能读取验证服务信息，正在重试。") }
        guard providers.contains("[\(authority)]") else {
            throw ProjectConnectionIssue.missingBridge
        }
    }

    func launch() async throws {
        try await verifyUser()
        try await verifyInstallation()
        let main = ["-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER"]
        let output = try await adb(["shell", "cmd", "package", "resolve-activity", "--brief", "--user", target.user] +
                                   main + [target.packageID])
        guard let component = output.split(whereSeparator: \.isNewline).map(String.init).first(where: {
            $0.hasPrefix(target.packageID + "/") &&
            $0.range(of: #"^[A-Za-z0-9_.]+/[A-Za-z0-9_.]+\z"#, options: .regularExpression) != nil
        }) else { throw ADBError.failed("没有找到当前应用的桌面入口。") }
        try await verifyUser()
        let result = try await adb(["shell", "am", "start", "-W", "--user", target.user] +
                                   main + ["-n", component])
        guard result.contains("Status: ok") else { throw ADBError.failed("请在手机上打开应用后刷新。") }
    }

    func read() async throws -> ProjectSnapshot {
        let data = try await send(action: "read", value: "", revision: "")
        return try ProjectSnapshot.parse(data, for: target)
    }

    func localDurations(product: String) async throws -> QALocalDurations {
        do {
            let data = try await send(action: "qaRead", value: "durations", revision: "")
            return try QALocalDurations.parse(data, target: target, product: product)
        } catch where error.localizedDescription.contains("QA 状态已改变") {
            throw ADBError.failed("当前手机包未接入本地时长，请安装新版 Debug 包并读取任务清单。")
        }
    }

    func editDurations(_ edit: QALocalDurations.Edit, snapshot: QALocalDurations) async throws -> QALocalDurations {
        guard snapshot.uid == target.uid, snapshot.packageID == target.packageID else {
            throw ADBError.failed("手机应用已改变，请重新读取时长。")
        }
        let data = try await send(action: "qaDuration", value: edit.value(in: snapshot), revision: snapshot.revision)
        let result = try QALocalDurations.parse(data, target: target, product: snapshot.product)
        guard result.day == snapshot.day, result.test == snapshot.test, result.revision != snapshot.revision else {
            throw ADBError.failed("任务状态已改变，请刷新时长。")
        }
        return result
    }

    func perform(_ action: String, value: String, snapshot: ProjectSnapshot) async throws {
        guard snapshot.uid == target.uid, snapshot.packageID == target.packageID,
              snapshot.allows(action, value: value) else { throw ADBError.failed("当前应用或环境不支持此操作。") }
        let data = try await send(action: action, value: value, revision: snapshot.revision)
        struct Receipt: Decodable { let accepted: Bool }
        guard (try? JSONDecoder().decode(Receipt.self, from: data))?.accepted == true else {
            throw ADBError.failed("未收到有效操作回执，请刷新核对。")
        }
    }

    private func send(action: String, value: String, revision: String) async throws -> Data {
        try await verifyUser()
        // Never surface raw run-as output. Some devices return diagnostic text with a zero exit code.
        guard let info = try? await adb(runAs + ["head", "-c", "160", "no_backup/logcatmini-v1"]),
              let endpoint = try? Endpoint(info) else {
            try Task.checkCancellation()
            try await verifyInstallation()
            throw ProjectConnectionIssue.inactive
        }
        let payload = try JSONEncoder().encode(Request(packageID: target.packageID, uid: target.uid,
                                                       action: action, value: value, revision: revision,
                                                       includeBeylaID: action == "read" ? true : nil))
        try Task.checkCancellation()
        let result = try await adb(["forward", "tcp:0", "localabstract:" + endpoint.socket])
        guard let port = UInt16(result), port > 0 else { throw ADBError.failed("无法分配项目验证端口。") }
        // This async function runs off the main actor. Never retry a command after bytes may have arrived.
        let response = Result {
            try Task.checkCancellation()
            return try exchange(port, endpoint, payload)
        }
        _ = try? await adb(["forward", "--remove", "tcp:\(port)"])
        try Task.checkCancellation()
        let data = try response.get()
        struct Failure: Decodable { let error: String }
        if let failure = try? JSONDecoder().decode(Failure.self, from: data) {
            throw ADBError.failed(String(failure.error.prefix(160)))
        }
        return data
    }

    private static func exchange(port: UInt16, endpoint: Endpoint, payload: Data) throws -> Data {
        let socket = try ADBForwardSocket(port: port)
        defer { socket.shutdown() }
        socket.setReadTimeout(seconds: 6)
        let nonce = try socket.read(count: 16)
        let proof = HMAC<SHA256>.authenticationCode(for: nonce + Data([0]) + payload, using: endpoint.key)
        var length = UInt32(payload.count).bigEndian
        let header = withUnsafeBytes(of: &length) { Data($0) }
        try Task.checkCancellation()
        try socket.write(header + payload + Data(proof))
        let size = try socket.read(count: 4).reduce(0) { ($0 << 8) | Int($1) }
        guard (1...524288).contains(size) else { throw ADBError.failed("手机返回的数据长度无效。") }
        let response = try socket.read(count: size)
        let signature = try socket.read(count: 32)
        guard HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: nonce + Data([1]) + response,
                                                       using: endpoint.key) else {
            throw ADBError.failed("手机会话验证失败，请重新连接。")
        }
        return response
    }
}
