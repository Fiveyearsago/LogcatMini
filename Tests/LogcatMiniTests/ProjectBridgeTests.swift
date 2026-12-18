import XCTest
import SwiftUI
import AppKit
import LogcatCore
@testable import LogcatMini

final class ProjectBridgeTests: XCTestCase {
    private let target = ProjectTarget(adb: "adb", serial: "phone",
                                       package: AndroidPackage(id: "example.check", uid: "1010011"))!
    private let revision = UUID().uuidString

    private var fixture: [String: Any] {
        ["version": 1, "uid": target.uid, "packageID": target.packageID, "test": true,
         "versionName": "1.0", "channel": "test", "account": "masked", "product": "qa",
         "host": "https://test.invalid", "revision": revision, "onPage": false, "covered": false,
         "allowed": ["settings", "open"], "controls": [
            ["id": "ads", "title": "广告", "value": "off", "options": []],
            ["id": "country", "title": "国家", "value": "BR", "options": [["id": "BR", "title": "巴西"]]]
         ]]
    }

    @MainActor func testFullBeylaIDIsRequestedOnlyOnPanelReadsAndCopiesExactly() async throws {
        let id = "a.0123456789abcdef0123456789abcdef"
        var full = fixture
        full["account"] = "••••cdef"
        full["beylaID"] = id
        let response = try JSONSerialization.data(withJSONObject: full)
        var operations = [String]()
        let bridge = ProjectBridge(target: target, adb: { args in
            if args.contains("get-current-user") { return "10" }
            if args.contains("run-as") { return "lcm_\(UUID()) \(UUID())\(UUID())" }
            return "48123"
        }, exchange: { _, _, data in
            let request = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let action = try XCTUnwrap(request["action"] as? String)
            operations.append(action)
            XCTAssertNil(request["beylaID"])
            if action == "read" {
                XCTAssertEqual(request["includeBeylaID"] as? Bool, true)
                return response
            }
            XCTAssertNil(request["includeBeylaID"])
            return Data(#"{"accepted":true}"#.utf8)
        })
        let snapshot = try await bridge.read()
        XCTAssertEqual(snapshot.account, "••••cdef")
        XCTAssertEqual(BeylaIDField.fullID(snapshot), id)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(BeylaIDField.copy(snapshot, to: board))
        XCTAssertEqual(board.string(forType: .string), id)
        try await bridge.perform("ads", value: "on", snapshot: snapshot)
        XCTAssertEqual(operations, ["read", "ads"])
        for invalid in [nil, "", "未就绪", "••••cdef", " "] as [String?] {
            full["beylaID"] = invalid
            let older = try ProjectSnapshot.parse(JSONSerialization.data(withJSONObject: full), for: target)
            XCTAssertNil(BeylaIDField.fullID(older))
            XCTAssertFalse(BeylaIDField.copy(older, to: board))
            XCTAssertEqual(board.string(forType: .string), id)
        }
    }

    func testRejectsUnsafeTargetsAndDiscovery() throws {
        for id in ["", "a;echo", "foo.bar;", "foo.bar\n", "a..b", "foo.$x"] {
            XCTAssertNil(ProjectTarget(adb: "adb", serial: "s", package: AndroidPackage(id: id, uid: "10201")))
        }
        XCTAssertNil(ProjectTarget(adb: "adb", serial: "s", package: AndroidPackage(id: "a.b", uid: "1,2")))
        XCTAssertEqual(target.user, "10")
        XCTAssertThrowsError(try ProjectBridge.Endpoint("lcm_bad secret"))
    }

    func testInvalidOrMismatchedResponsesNeverExposeControls() throws {
        let valid = try ProjectSnapshot.parse(JSONSerialization.data(withJSONObject: fixture), for: target)
        XCTAssertTrue(valid.allows("ads", value: "on"))
        XCTAssertFalse(valid.allows("ads", value: "true"))
        XCTAssertFalse(valid.allows("country", value: "US"))
        XCTAssertFalse(valid.allows("start"))
        for (key, value) in ["uid": 10011, "packageID": "another.app", "version": 2, "test": "yes",
                             "controls": NSNull(), "revision": "bad"] as [String: Any] {
            var bad = fixture; bad[key] = value
            XCTAssertThrowsError(try ProjectSnapshot.parse(JSONSerialization.data(withJSONObject: bad), for: target))
        }
        var prod = fixture
        prod["test"] = false
        prod["host"] = "https://production.invalid"
        prod["allowed"] = ["settings", "open", "start", "test", "production"]
        let current = try ProjectSnapshot.parse(JSONSerialization.data(withJSONObject: prod), for: target)
        XCTAssertTrue(current.allows("ads", value: "on"))
        XCTAssertTrue(current.allows("open"))
        XCTAssertTrue(current.allows("test"))
        XCTAssertFalse(current.allows("test", value: "force"))
        XCTAssertFalse(current.allows("production"))
        XCTAssertFalse(current.allows("start"))
        XCTAssertFalse(current.needsProductionUpdate)
        prod["allowed"] = ["test", "settingsPage"]
        let legacy = try ProjectSnapshot.parse(JSONSerialization.data(withJSONObject: prod), for: target)
        XCTAssertTrue(legacy.needsProductionUpdate)
        XCTAssertTrue(legacy.allows("test"))
        XCTAssertTrue(legacy.allows("settingsPage"))
        XCTAssertFalse(legacy.allows("ads", value: "on"))
        XCTAssertFalse(legacy.allows("open"))
    }

    func testMultiUserAndFailingExchangeRemoveOnlyTheirForward() async throws {
        var calls = [[String]]()
        let bridge = ProjectBridge(target: target, adb: { args in
            calls.append(args)
            if args.contains("get-current-user") { return "10" }
            if args.contains("run-as") { return "lcm_\(UUID()) \(UUID())\(UUID())" }
            return "48123"
        }, exchange: { _, _, _ in throw ADBError.failed("timeout") })
        do { _ = try await bridge.read(); XCTFail("unexpected success") }
        catch { XCTAssertEqual(error.localizedDescription, "timeout") }
        XCTAssertEqual(calls.count, 4)
        XCTAssertEqual(calls.dropFirst().first?.prefix(5), ["shell", "run-as", target.packageID, "--user", "10"])
        XCTAssertEqual(calls.last, ["forward", "--remove", "tcp:48123"])
    }

    func testChangedProfileStopsBeforeDiscoveringTheApp() async {
        var calls = 0
        let client = ProjectBridge(target: target, adb: { _ in calls += 1; return "0" })
        do { _ = try await client.read(); XCTFail() } catch { XCTAssertEqual(calls, 1) }
    }

    @MainActor func testNoWriteReplayAfterReceiptIsLost() async throws {
        var page = fixture
        page["test"] = false
        page["host"] = "https://production.invalid"
        page["onPage"] = true
        page["allowed"] = ["start", "exit"]
        page["check"] = ["running": false, "restoring": false, "balanceError": false,
                         "historyError": false, "initializationFailed": false, "before": "—", "after": "—",
                         "count": 0, "failed": 0, "passed": 0, "rows": []] as [String: Any]
        let response = try JSONSerialization.data(withJSONObject: page)
        var operations: [String] = []
        var cleanups = 0
        let bridge = ProjectBridge(target: target, adb: { args in
            if args.contains("get-current-user") { return "10" }
            if args.contains("run-as") { return "lcm_\(UUID()) \(UUID())\(UUID())" }
            if args.contains("--remove") { cleanups += 1 }
            return "48123"
        }, exchange: { _, _, data in
            let request = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let action = try XCTUnwrap(request?["action"] as? String)
            operations.append(action)
            if action == "start" { throw ADBError.failed("lost receipt") }
            return response
        })
        let controller = ProjectCheckController(bridge: bridge)
        defer { controller.close() }
        func waitForCompletion() async throws {
            for _ in 0..<100 where controller.busy { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertFalse(controller.busy)
        }
        controller.refresh()
        try await waitForCompletion()
        controller.apply("start", revision: revision)
        try await waitForCompletion()
        XCTAssertNil(controller.state)
        XCTAssertEqual(controller.lastKnown?.revision, revision)
        XCTAssertNotNil(controller.error)
        controller.refresh()
        try await waitForCompletion()
        XCTAssertNil(controller.lastKnown)
        XCTAssertEqual(operations, ["read", "start", "read"])
        XCTAssertEqual(cleanups, 3)
    }

    func testLaunchRefusesMissingProviderAndMismatchedUID() async {
        for provider in ["", "[example.check.logcatmini.debug]:"] {
            var launched = false
            let client = ProjectBridge(target: target, adb: { args in
                if args.contains("get-current-user") { return "10" }
                if args.contains("dumpsys") { return provider }
                if args.contains("run-as") { return provider.isEmpty ? "1010011" : "1010012" }
                if args.contains("resolve-activity") { return "example.check/.Main" }
                launched = true
                return "Status: ok"
            })
            do { try await client.launch(); XCTFail() } catch { XCTAssertFalse(launched) }
        }
    }

    func testDiscoveryDistinguishesUnsupportedAndInactiveBuilds() async {
        for issue in [ProjectConnectionIssue.missingBridge, .notDebuggable, .inactive, .changedUID] {
            let bridge = ProjectBridge(target: target, adb: { args in
                if args.contains("get-current-user") { return "10" }
                if args.contains("head") { return "run-as: unavailable" }
                if args.contains("id") {
                    if issue == .notDebuggable { throw ADBError.failed("run-as: package not debuggable") }
                    return issue == .changedUID ? "500" : "1010011"
                }
                if args.contains("dumpsys") { return issue == .missingBridge ? "Package [example.check]" : "[example.check.logcatmini.debug]:" }
                XCTFail("Unexpected launch or forward")
                return ""
            })
            do { _ = try await bridge.read(); XCTFail() }
            catch { XCTAssertEqual(error as? ProjectConnectionIssue, issue) }
        }
    }

    func testProductionPageRespectsRunAndPageState() throws {
        var page = fixture
        page["test"] = false
        page["onPage"] = true
        page["allowed"] = ["settingsPage", "settings", "start", "retry", "exit", "stop", "test"]
        for running in [true, false] {
            page["check"] = ["running": running, "restoring": false, "balanceError": false,
                             "historyError": false, "initializationFailed": false, "before": "—", "after": "—",
                             "count": 0, "failed": 0, "passed": 0, "rows": []] as [String: Any]
            let s = try ProjectSnapshot.parse(JSONSerialization.data(withJSONObject: page), for: target)
            XCTAssertEqual(s.allows("exit"), !running)
            XCTAssertEqual(s.allows("start"), !running)
            XCTAssertEqual(s.allows("stop"), running)
            for action in ["settingsPage", "retry", "test", "production"] { XCTAssertFalse(s.allows(action)) }
            page["covered"] = true
            let covered = try ProjectSnapshot.parse(JSONSerialization.data(withJSONObject: page), for: target)
            XCTAssertEqual(covered.allows("stop"), running)
            XCTAssertFalse(covered.allows("start"))
            XCTAssertFalse(covered.allows("exit"))
            page["covered"] = false
            XCTAssertFalse(s.allows("ads", value: "on"))
        }
    }

    @MainActor func testConfirmationPausesSyncAndRejectsAChangedSnapshot() async throws {
        var page = fixture
        page["stableReads"] = true
        let original = try JSONSerialization.data(withJSONObject: page)
        page["revision"] = UUID().uuidString
        page["screen"] = "ProductSettingsActivity"
        let updated = try JSONSerialization.data(withJSONObject: page)
        var reads = 0
        let bridge = ProjectBridge(target: target, adb: { args in
            if args.contains("get-current-user") { return "10" }
            if args.contains("run-as") { return "lcm_\(UUID()) \(UUID())\(UUID())" }
            return "48888"
        }, exchange: { _, _, data in
            let request = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            XCTAssertEqual(request?["action"] as? String, "read")
            reads += 1
            return reads == 1 ? original : updated
        })
        let controller = ProjectCheckController(bridge: bridge)
        defer { controller.close() }
        controller.refresh()
        for _ in 0..<100 where controller.busy { try await Task.sleep(nanoseconds: 10_000_000) }
        controller.confirming(true)
        controller.refresh()
        try await Task.sleep(nanoseconds: 2_200_000_000)
        XCTAssertEqual(controller.state?.revision, revision)
        controller.confirming(false)
        for _ in 0..<60 where controller.state?.screen == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(controller.state?.pageName, "调试设置")
        XCTAssertEqual(controller.events.count, 2)
        controller.apply("ads", value: "on", revision: revision)
        XCTAssertNotNil(controller.error)
        XCTAssertFalse(controller.busy)
        XCTAssertEqual(reads, 2)
    }

    @MainActor func testTransientDiscoveryFailureReconnectsWithoutLaunching() async throws {
        let data = try JSONSerialization.data(withJSONObject: fixture)
        var attempts = 0
        let bridge = ProjectBridge(target: target, adb: { args in
            if args.contains("get-current-user") { return "10" }
            if args.contains("head") {
                attempts += 1
                if attempts > 1 { return "lcm_\(UUID()) \(UUID())\(UUID())" }
            }
            if args.contains("run-as") { throw ADBError.failed("device offline") }
            XCTAssertTrue(args.contains("forward"))
            return "48888"
        }, exchange: { _, _, _ in data })
        let controller = ProjectCheckController(bridge: bridge)
        defer { controller.close() }
        controller.refresh()
        for _ in 0..<100 where controller.busy { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(controller.incompatible)
        XCTAssertNotNil(controller.error)
        for _ in 0..<80 where controller.state == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(controller.state?.revision, revision)
        XCTAssertNil(controller.error)
    }

    @MainActor func testPromptInvalidatesInFlightSilentRead() async throws {
        var page = fixture
        page["stableReads"] = true
        let original = try JSONSerialization.data(withJSONObject: page)
        page["revision"] = UUID().uuidString
        let changed = try JSONSerialization.data(withJSONObject: page)
        let reading = expectation(description: "silent read in flight")
        let release = DispatchSemaphore(value: 0)
        var reads = 0
        let bridge = ProjectBridge(target: target, adb: { args in
            if args.contains("get-current-user") { return "10" }
            if args.contains("run-as") { return "lcm_\(UUID()) \(UUID())\(UUID())" }
            return "48888"
        }, exchange: { _, _, _ in
            reads += 1
            if reads == 1 { return original }
            reading.fulfill()
            _ = release.wait(timeout: .now() + 2)
            return changed
        })
        let controller = ProjectCheckController(bridge: bridge)
        defer { controller.close() }
        controller.refresh()
        await fulfillment(of: [reading], timeout: 5)
        XCTAssertFalse(controller.busy)
        controller.confirming(true)
        release.signal()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(controller.state?.revision, revision)
    }

    private func mockBridge(_ data: Data, hold: Bool = false) -> ProjectBridge {
        ProjectBridge(target: target, adb: { args in
            if args.contains("get-current-user") { return "10" }
            if args.contains("run-as") { return "lcm_\(UUID()) \(UUID())\(UUID())" }
            return "48888"
        }, exchange: { _, _, _ in
            if hold { Thread.sleep(forTimeInterval: 0.1) }
            return data
        })
    }

    @MainActor func testPanelIgnoresLateReadAfterClose() async throws {
        let controller = ProjectCheckController(bridge: mockBridge(try JSONSerialization.data(withJSONObject: fixture), hold: true))
        controller.refresh()
        try await Task.sleep(nanoseconds: 10_000_000)
        controller.close()
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertNil(controller.state)
        XCTAssertNil(controller.error)
        XCTAssertFalse(controller.busy)
    }

    @MainActor func testProjectLogInspectionPreservesFilters() async throws {
        let name = "project-logs-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        let model = LogViewModel(defaults: defaults)
        defer { model.shutdown(); defaults.removePersistentDomain(forName: name) }
        let sample = ["ProjectCheck: action=open", "Reward: LUCKY_REWARD failed", "Other: Skip"]
        model.ingest(sample.enumerated().compactMap { i, line in
            LogParser.parse("2026-12-12 12:48:03.420 901 902 I " + line, id: UInt64(i+1))
        })
        model.only("Other")
        for (code, id) in [(nil as String?, 1), ("LUCKY_REWARD", 2)] {
            model.showProjectLogs(taskCode: code)
            for _ in 0..<50 where model.analyzing { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertEqual(model.displayed.map(\.id), [UInt64(id)])
            XCTAssertTrue(model.endInspection())
            XCTAssertEqual(model.displayed.map(\.id), [3])
        }
    }

    @MainActor func testProjectPanelLayout() async throws {
        var fixture = self.fixture
        fixture["appName"] = "WiFiPop"
        fixture["account"] = "••••cdef"
        fixture["beylaID"] = "a.0123456789abcdef0123456789abcdef"
        fixture["test"] = false
        fixture["host"] = "https://production.invalid"
        fixture["stableReads"] = true
        fixture["screen"] = "ProductSettingsActivity"
        let shortcuts = ProjectPhoneTool.shortcuts.map(\.rawValue)
        fixture["shortcuts"] = shortcuts
        fixture["toolScope"] = UUID().uuidString
        fixture["wallet"] = ["inspected": false]
        fixture["allowed"] = ["test", "settings", "scenario", "open", "inspectBalance", "setBalance", "clearBalance"] + shortcuts
        fixture["controls"] = [
            ["id": "language", "title": "应用语言", "value": "pt-BR",
             "options": [["id": "pt-BR", "title": "葡萄牙语（巴西）", "country": "BR"]]],
            ["id": "country", "title": "请求国家", "value": "BR", "options": [["id": "BR", "title": "BR"]]],
            ["id": "ads", "title": "模拟广告（100 毫秒加载）", "value": "off", "options": []],
            ["id": "capture", "title": "游戏截图和录屏", "value": "on", "options": []],
            ["id": "buildType", "title": "Override Build Type", "value": "debug", "options": [["id": "debug", "title": "debug"]]],
            ["id": "verbose", "title": "详细日志", "value": "on", "options": []],
            ["id": "file", "title": "手机日志写入文件", "value": "off", "options": []]
        ] as [[String: Any]]
        for page in [false, true] {
            if page {
                fixture["onPage"] = true
                fixture["allowed"] = ["exit", "start", "retry"]
                fixture["check"] = [
                    "running": false, "restoring": false, "balanceError": false, "historyError": false,
                    "initializationFailed": false, "count": 1, "passed": 0, "failed": 1, "before": "20", "after": "26",
                    "rows": [["code": "LUCKY_REWARD", "name": "幸运翻牌", "status": "FAILED", "label": "失败",
                              "report": true, "claim": true, "reward": "6", "balance": "26", "failedStage": "刷新服务端余额"]]
                ] as [String: Any]
            }
            let data = try JSONSerialization.data(withJSONObject: fixture)
            let s = try ProjectSnapshot.parse(data, for: target)
            XCTAssertEqual(s.allows("retry"), page)
            XCTAssertEqual(s.allows("start"), page)
            XCTAssertEqual(s.allows("scenario", value: "pt-BR"), !page)
            XCTAssertEqual(s.allows("buildType", value: "debug"), !page)
            XCTAssertNil(ProjectCheckController.mismatch(s, "buildType", "debug", previous: s))
            var other = fixture
            other["host"] = "https://other.invalid"
            let changed = try ProjectSnapshot.parse(JSONSerialization.data(withJSONObject: other), for: target)
            XCTAssertNotNil(ProjectCheckController.mismatch(changed, "buildType", "debug", previous: s))
            XCTAssertNotNil(ProjectCheckController.mismatch(s, "scenario", "pt-BR"))
            let palette = AppTheme.nightfall.palette(for: .dark)
            let view = CheckWorkspace(bridge: mockBridge(data), palette: palette) { _ in }
                .foregroundColor(palette.text).tint(palette.accent).environment(\.colorScheme, .dark)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 750, height: 465),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 320_000_000)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width, 750)
            if let path = ProcessInfo.processInfo.environment["LOGCAT_MINI_CHECK_PREVIEW"] {
                window.setContentSize(NSSize(width: 960, height: 675))
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 120_000_000)
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: path).appendingPathComponent(page ? "tasks.png" : "settings.png"))
            }
        }
    }

    @MainActor func testWalletDecimalsAndShortcutBoundaries() throws {
        let normalize = ProjectSnapshot.Wallet.normalized
        XCTAssertEqual(normalize(" 000.00 "), "0")
        XCTAssertEqual(normalize("123456789012345678.10001000"), "123456789012345678.10001")
        for invalid in ["", "-1", "1e3", ".25", "9.", "1.123456789", "1234567890123456789", "NaN"] {
            XCTAssertNil(normalize(invalid))
        }
        var snapshot = fixture
        let tools = ProjectPhoneTool.shortcuts.map(\.rawValue)
        snapshot["shortcuts"] = tools
        snapshot["toolScope"] = UUID().uuidString
        snapshot["allowed"] = tools + ["inspectBalance", "setBalance", "clearBalance", "settings"]
        func parse() throws -> ProjectSnapshot {
            try ProjectSnapshot.parse(JSONSerialization.data(withJSONObject: snapshot), for: target)
        }
        XCTAssertFalse(try parse().allows("setBalance", value: "0"))
        snapshot["wallet"] = ["inspected": true, "local": "0.00000001"] as [String: Any]
        let active = try parse()
        XCTAssertTrue(active.allows("setBalance", value: "0"))
        XCTAssertFalse(active.allows("setBalance", value: "-2"))
        XCTAssertTrue(active.allows("clearBalance"))
        XCTAssertNil(ProjectCheckController.mismatch(active, "setBalance", "0.00000001"))
        XCTAssertNotNil(ProjectCheckController.mismatch(active, "clearBalance", ""))
        for tool in tools {
            XCTAssertTrue(active.allows(tool))
            XCTAssertFalse(active.allows(tool, value: "force"))
        }
        XCTAssertFalse(active.allows("resetIdentity"))
        XCTAssertFalse(active.allows("submitIncome"))
        snapshot["test"] = false
        snapshot["host"] = "https://production.invalid"
        let production = try parse()
        XCTAssertTrue(production.allows("setBalance", value: "1"))
        for tool in tools { XCTAssertTrue(production.allows(tool)) }
        for (field, flag) in [("occupied", true), ("onPage", true), ("covered", true)] {
            snapshot[field] = flag
            let blocked = try parse()
            XCTAssertFalse(blocked.allows("setBalance", value: "1"))
            for tool in tools { XCTAssertFalse(blocked.allows(tool)) }
            snapshot[field] = !flag
        }
    }

    @MainActor func testToolRequiresMatchingPhoneScopeAndEndsWhenDialogCloses() async throws {
        for change in ["scope", "host", "none", "testServer"] {
            let scope = UUID().uuidString
            var page = fixture
            if change != "testServer" {
                page["test"] = false
                page["host"] = "https://production.invalid"
            }
            page["screen"] = "MainActivity"
            page["toolScope"] = scope
            page["allowed"] = ["cloudConfig", "settingsPage"]
            page["shortcuts"] = ["cloudConfig"]
            let first = try JSONSerialization.data(withJSONObject: page)
            page["screen"] = "ProductSettingsActivity"
            if change == "scope" { page["toolScope"] = UUID().uuidString }
            if change == "host" { page["host"] = "https://other.invalid" }
            let second = try JSONSerialization.data(withJSONObject: page)
            page["occupied"] = true
            page["activeTool"] = "cloudConfig"
            page["toolID"] = UUID().uuidString
            let dialog = try JSONSerialization.data(withJSONObject: page)
            let opened = try ProjectSnapshot.parse(dialog, for: target)
            XCTAssertEqual(opened.verifiedTool, .cloudConfig)
            page["toolID"] = "invalid"
            let invalid = try ProjectSnapshot.parse(JSONSerialization.data(withJSONObject: page), for: target)
            XCTAssertNil(invalid.verifiedTool)
            var calls: [String] = []
            var replies = [first, second, dialog, second]
            let bridge = ProjectBridge(target: target, adb: { args in
                if args.contains("get-current-user") { return "10" }
                if args.contains("run-as") { return "lcm_\(UUID()) \(UUID())\(UUID())" }
                return "48888"
            }, exchange: { _, _, data in
                let request = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let action = try XCTUnwrap(request?["action"] as? String)
                calls.append(action)
                if action != "read" { return Data(#"{"accepted":true}"#.utf8) }
                return replies.isEmpty ? second : replies.removeFirst()
            })
            let controller = ProjectCheckController(bridge: bridge)
            defer { controller.close() }
            func settle() async throws {
                for _ in 0..<200 where controller.busy { try await Task.sleep(nanoseconds: 10_000_000) }
                XCTAssertFalse(controller.busy)
            }
            controller.refresh()
            try await settle()
            controller.apply("cloudConfig", revision: revision)
            try await settle()
            if change == "scope" || change == "host" {
                XCTAssertEqual(calls, ["read", "settingsPage", "read"])
                XCTAssertNil(controller.phoneTool)
                XCTAssertNotNil(controller.error)
            } else {
                XCTAssertEqual(controller.phoneTool, .cloudConfig)
                XCTAssertTrue(controller.canResumeTool)
                controller.refresh()
                try await settle()
                XCTAssertNil(controller.phoneTool)
                XCTAssertFalse(controller.canResumeTool)
            }
        }
    }

    // Requires an idle WiFiPop Debug settings page already on production. Never switch hosts or run tasks.
    func testConnectedProductionSettingsWithoutSwitchingHosts() async throws {
        guard let serial = ProcessInfo.processInfo.environment["LOGCAT_MINI_WIFIPOP_PRODUCTION_DEVICE"],
              !serial.isEmpty, let path = ADB.locate() else { throw XCTSkip("Requires a designated WiFiPop phone") }
        let pkg = "com.wificash.wifijoy.cash.me"
        func adb(_ args: [String]) async throws -> String {
            try await ADB.run(path: path, arguments: ["-s", serial] + args)
        }
        let packages = try await adb(["shell", "cmd", "package", "list", "packages", "--user", "current", "-U", pkg])
        let installed = try XCTUnwrap(AndroidPackage.parse(packages).first { $0.id == pkg })
        let client = ProjectBridge(target: try XCTUnwrap(ProjectTarget(adb: path, serial: serial, package: installed)))
        let initial = try await client.read()
        guard initial.product == "wifiPop", !initial.test, initial.screen == "ProductSettingsActivity",
              initial.occupied != true, !initial.onPage, initial.stableReads == true,
              let original = initial.controls.first(where: { $0.id == "capture" })?.value else {
            throw ADBError.failed("Expected idle WiFiPop production settings")
        }
        let flipped = original == "on" ? "off" : "on"
        func current() async throws -> ProjectSnapshot {
            let s = try await client.read()
            guard !s.test, s.host == initial.host, s.account == initial.account, s.product == initial.product else {
                throw ADBError.failed("Device context changed")
            }
            return s
        }
        func checkNativeRow(_ value: String) async throws {
            let dump = try await adb(["exec-out", "uiautomator", "dump", "/dev/tty"])
            let nodes = dump.components(separatedBy: "<node ")
            let toggle = nodes.first { $0.contains(pkg + ":id/settings_allow_screen_capture\"") }
            XCTAssertTrue(toggle?.contains("checked=\"\(value == "on")\"") == true)
            XCTAssertTrue(nodes.contains { $0.contains(":id/setting_api_environment_help\"") && $0.contains(initial.host) })
        }
        for tool in ProjectPhoneTool.shortcuts { XCTAssertTrue(initial.allows(tool.rawValue)) }
        XCTAssertTrue(initial.allows("setBalance", value: "1"))
        XCTAssertTrue(initial.allows("open"))
        XCTAssertTrue(initial.allows("verbose", value: "on"))
        try await checkNativeRow(original)
        do {
            try await client.perform("capture", value: flipped, snapshot: initial)
            let changed = try await current()
            XCTAssertEqual(changed.controls.first { $0.id == "capture" }?.value, flipped)
            try await checkNativeRow(flipped)
            try await client.perform("capture", value: original, snapshot: changed)
            let restored = try await current()
            XCTAssertEqual(restored.controls.map(\.value), initial.controls.map(\.value))
            try await checkNativeRow(original)
            try await client.perform("open", value: "", snapshot: restored)
            try await Task.sleep(nanoseconds: 700_000_000)
            var page = try await current()
            for _ in 0..<20 where page.check?.restoring == true || page.check == nil {
                try await Task.sleep(nanoseconds: 200_000_000)
                page = try await current()
            }
            XCTAssertTrue(page.onPage)
            XCTAssertEqual(page.check?.running, false)
            XCTAssertTrue(page.allows("start"))
            XCTAssertFalse(page.allows("capture", value: flipped))
            try await client.perform("exit", value: "", snapshot: page)
            try await Task.sleep(nanoseconds: 700_000_000)
            let result = try await current()
            XCTAssertEqual(result.screen, initial.screen)
            XCTAssertEqual(result.controls.map(\.value), initial.controls.map(\.value))
            XCTAssertEqual(result.wallet?.local, initial.wallet?.local)
        } catch {
            if let now = try? await current() {
                if now.allows("exit") {
                    try await client.perform("exit", value: "", snapshot: now)
                } else if now.screen == initial.screen, now.allows("capture", value: original),
                          now.controls.first(where: { $0.id == "capture" })?.value == flipped {
                    try await client.perform("capture", value: original, snapshot: now)
                }
            }
            throw error
        }
    }

    // Explicit opt-in only. Exercise the existing GOCharge Debug install, never start/retry a task.
    @MainActor func testConnectedPhoneSettingsRoundTrip() async throws {
        guard let serial = ProcessInfo.processInfo.environment["LOGCAT_MINI_GOCHARGE_SETTINGS_DEVICE"],
              !serial.isEmpty, let path = ADB.locate() else { throw XCTSkip("Requires a designated Debug phone") }
        let pkg = "com.charge.cash.rewards"
        func adb(_ args: [String]) async throws -> String {
            try await ADB.run(path: path, arguments: ["-s", serial] + args)
        }
        let packages = try await adb(["shell", "cmd", "package", "list", "packages", "--user", "current", "-U", pkg])
        let installed = try XCTUnwrap(AndroidPackage.parse(packages).first { $0.id == pkg })
        let bridge = ProjectBridge(target: try XCTUnwrap(ProjectTarget(adb: path, serial: serial, package: installed)))
        if (try? await bridge.read()) == nil { try await bridge.launch() }
        let controller = ProjectCheckController(bridge: bridge)
        defer { controller.close() }
        func result() async throws -> ProjectSnapshot {
            for _ in 0..<160 where controller.busy { try await Task.sleep(nanoseconds: 100_000_000) }
            guard let s = controller.state, !controller.busy, controller.error == nil else {
                throw ADBError.failed(controller.error ?? "Timed out")
            }
            return s
        }
        func apply(_ id: String, _ value: String = "") async throws -> ProjectSnapshot {
            let current = try XCTUnwrap(controller.state)
            controller.apply(id, value: value, revision: current.revision)
            return try await result()
        }
        func scrollSettings(down: Bool) async throws {
            let screen = try await adb(["shell", "wm", "size"])
            let size = screen.split(whereSeparator: \.isWhitespace).last?.split(separator: "x").compactMap { Int($0) } ?? []
            let focus = try await adb(["shell", "dumpsys", "window", "|", "grep", "mCurrentFocus"])
            guard size.count == 2, focus.contains(pkg + "/com.basedemo.innertest.ProductSettingsActivity") else {
                throw ADBError.failed("请保持调试设置在前台")
            }
            let x = String(size[0] / 2), top = String(size[1] / 6), bottom = String(5 * size[1] / 6)
            _ = try await adb(["shell", "input", "swipe", x, down ? bottom : top, x, down ? top : bottom, "560"])
            try await Task.sleep(nanoseconds: 600_000_000)
        }
        func checkScreen(_ state: ProjectSnapshot, logger: Bool = false) async throws {
            let xml = try await adb(["exec-out", "uiautomator", "dump", "/dev/tty"])
            let nodes = xml.components(separatedBy: "<node ")
            func row(_ id: String) -> String {
                nodes.first { $0.contains(pkg + ":id/" + id + "\"") } ?? ""
            }
            if logger {
                let enabled = state.controls.first { $0.id == "verbose" }?.value == "on"
                XCTAssertTrue(row("settings_logger_level").contains("checked=\"\(enabled)\""))
            } else {
                XCTAssertTrue(row("setting_api_environment").contains(state.test ? "测试" : "正式"))
                XCTAssertTrue(row("setting_api_environment_help").contains(state.host))
            }
        }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        controller.refresh()
        var initial = try await result()
        guard initial.product == "chargecash", initial.stableReads == true, !initial.onPage,
              !initial.test, initial.controls.first(where: { $0.id == "ads" })?.value == "off",
              let verbose = initial.controls.first(where: { $0.id == "verbose" })?.value else {
            throw XCTSkip("Expected idle production Debug configuration")
        }
        if initial.allows("settingsPage") { initial = try await apply("settingsPage") }
        XCTAssertEqual(initial.screen, "ProductSettingsActivity")
        try await scrollSettings(down: false)
        try await checkScreen(initial)
        let refreshed = try await bridge.read()
        XCTAssertEqual(refreshed.revision, initial.revision)
        var capture: String?
        var temporaryBalance = false
        do {
            let test = try await apply("test")
            XCTAssertEqual(test.host, initial.targetHost)
            try await checkScreen(test)
            if ProcessInfo.processInfo.environment["LOGCAT_MINI_TEST_SHORTCUTS"] == "1" {
                let original = try XCTUnwrap(test.controls.first { $0.id == "capture" }?.value)
                capture = original
                let flipped = try await apply("capture", original == "on" ? "off" : "on")
                XCTAssertNotEqual(flipped.controls.first { $0.id == "capture" }?.value, original)
                let xml = try await adb(["exec-out", "uiautomator", "dump", "/dev/tty"])
                let toggle = xml.components(separatedBy: "<node ").first { $0.contains(pkg + ":id/settings_allow_screen_capture\"") }
                XCTAssertTrue(toggle?.contains("checked=\"\(original != "on")\"") == true)
                _ = try await apply("capture", original)
                capture = nil
                let wallet = try await apply("inspectBalance")
                guard wallet.wallet?.local == nil else { throw ADBError.failed("保留现有测试余额") }
                temporaryBalance = true
                let changed = try await apply("setBalance", "17.0625")
                XCTAssertEqual(changed.wallet?.local, "17.0625")
                let restored = try await apply("clearBalance")
                XCTAssertNil(restored.wallet?.local)
                temporaryBalance = false
                XCTAssertEqual(restored.controls.first { $0.id == "buildType" }?.options.count, 5)
            }
            try await scrollSettings(down: true)
            try await checkScreen(try await apply("verbose", verbose == "on" ? "off" : "on"), logger: true)
            try await checkScreen(try await apply("verbose", verbose), logger: true)
            try await scrollSettings(down: false)
            let page = try await apply("open")
            XCTAssertTrue(page.onPage)
            XCTAssertFalse(page.check?.running == true)
            // A separate client leaves the page. No manual refresh from this controller.
            var remote = try await bridge.read()
            for _ in 0..<20 where remote.check?.restoring == true {
                try await Task.sleep(nanoseconds: 100_000_000)
                remote = try await bridge.read()
            }
            try await bridge.perform("exit", value: "", snapshot: remote)
            for _ in 0..<60 where controller.state?.onPage != false {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertEqual(controller.state?.screen, "ProductSettingsActivity")
            try await checkScreen(try await apply("production"))
        } catch {
            // Restore from fresh state only. Never replay an uncertain operation or override another account.
            if var now = try? await bridge.read(), now.account == initial.account, now.test {
                if now.allows("exit") {
                    try await bridge.perform("exit", value: "", snapshot: now)
                    try await Task.sleep(nanoseconds: 600_000_000)
                    now = try await bridge.read()
                }
                if let capture, now.controls.first(where: { $0.id == "capture" })?.value != capture {
                    try await bridge.perform("capture", value: capture, snapshot: now)
                    now = try await bridge.read()
                }
                if temporaryBalance && now.wallet?.local == "17.0625" {
                    try await bridge.perform("clearBalance", value: "", snapshot: now)
                    now = try await bridge.read()
                }
                if now.controls.first(where: { $0.id == "verbose" })?.value != verbose {
                    try await bridge.perform("verbose", value: verbose, snapshot: now)
                    now = try await bridge.read()
                }
                if now.allows("production") { try await bridge.perform("production", value: "", snapshot: now) }
            }
            throw error
        }
    }

    // Opt in only on a fresh, isolated offline emulator. No start/retry or server requests.
    func testOfflineEmulatorRoundTrip() async throws {
        guard let serial = ProcessInfo.processInfo.environment["LOGCAT_MINI_OFFLINE_CHECK_EMULATOR"],
              serial.hasPrefix("emulator-"), let path = ADB.locate() else { throw XCTSkip("Requires isolated emulator") }
        let pkg = "com.charge.cash.rewards"
        let network = try await ADB.run(path: path, arguments: ["-s", serial, "shell", "dumpsys", "connectivity"])
        guard network.contains("Active default network: none") else { throw XCTSkip("Device must be offline") }
        let packages = try await ADB.run(path: path, arguments: ["-s", serial, "shell", "cmd", "package",
                                                                "list", "packages", "--user", "current", "-U", pkg])
        let installed = try XCTUnwrap(AndroidPackage.parse(packages).first { $0.id == pkg })
        let client = ProjectBridge(target: try XCTUnwrap(ProjectTarget(adb: path, serial: serial, package: installed)))
        try await client.launch()
        try await Task.sleep(nanoseconds: 800_000_000)
        var state = try await client.read()
        XCTAssertEqual(state.product, "chargecash")
        func apply(_ action: String, _ value: String = "") async throws {
            try await client.perform(action, value: value, snapshot: state)
            try await Task.sleep(nanoseconds: 800_000_000)
            state = try await client.read()
        }
        if state.onPage { try await apply("exit") }
        if !state.test { try await apply("test") }
        XCTAssertTrue(state.test)
        let old = state
        try await apply("country", "BR")
        XCTAssertEqual(state.controls.first { $0.id == "country" }?.value, "BR")
        do { try await client.perform("country", value: "US", snapshot: old); XCTFail("Accepted a stale snapshot") }
        catch { XCTAssertTrue(error.localizedDescription.contains("已变化")) }
        state = try await client.read()
        try await apply("verbose", "off")
        XCTAssertEqual(state.controls.first { $0.id == "verbose" }?.value, "off")
        try await apply("verbose", "on")
        try await apply("file", "on")
        XCTAssertEqual(state.controls.first { $0.id == "file" }?.value, "on")
        try await apply("file", "off")
        XCTAssertEqual(state.controls.first { $0.id == "file" }?.value, "off")
        try await apply("ads", "off")
        XCTAssertTrue(state.allows("production"))
        try await apply("ads", "on")
        XCTAssertTrue(state.allows("production"))
        try await apply("scenario", "pt-BR")
        XCTAssertEqual(state.controls.first { $0.id == "country" }?.value, "BR")
        XCTAssertEqual(state.controls.first { $0.id == "language" }?.value, "pt-BR")
        try await apply("language", "auto")
        XCTAssertEqual(state.controls.first { $0.id == "country" }?.value, "auto")
        try await apply("open")
        XCTAssertTrue(state.onPage)
        XCTAssertEqual(state.check?.running, false)
        XCTAssertFalse(state.allows("country", value: "BR"))
        try await apply("exit")
        XCTAssertFalse(state.onPage)
    }
}
