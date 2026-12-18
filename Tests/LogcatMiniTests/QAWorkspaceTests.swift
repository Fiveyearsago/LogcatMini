import XCTest
import SwiftUI
import AppKit
import LogcatCore
@testable import LogcatMini

final class QAWorkspaceTests: XCTestCase {
    @MainActor func testSingleAndPrerequisitesRequireALiveListedTaskAndSeparateApproval() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("products/demo")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"productId":"demo","identity":{"applicationId":"qa.demo","appName":"Demo"}}"#.utf8)
            .write(to: folder.appendingPathComponent("product.json"))
        let script = root.appendingPathComponent("lcqa")
        let stub = #"""
        #!/bin/sh
        set -eu
        if test "$1 $2" = "task list"; then
            case " $* " in *" --confirm-write "*|*" --with-prerequisites "*) exit 9 ;; esac
            title="task list list"; id=1; status=LISTED; run='{}'
        else
            test "$1 $2 $3 $4" = "task run DAILY_FLIP_MATCH --single"
            case " $* " in *" --mode production --account A --confirm-write --with-prerequisites "*) ;; *) exit 8 ;; esac
            title="task run prep:DAILY_FLIP_MATCH"; id=2; status=PASS
            run='{"singleTask":"DAILY_FLIP_MATCH","withPrerequisites":true,"newReports":2,"newClaims":2,"recovered":0}'
        fi
        dir="$PWD/outputs/lcqa/demo/$id"
        mkdir -p "$dir"
        cat > "$dir/report.json" <<JSON
        {"schema":1,"product":"demo","packageID":"qa.demo","version":"1","title":"$title","created":"2026-12-17T11:00:00",
        "device":{"device":"phone","environment":"production","uid":12345},"state":{"test":false,"account":"A","taskQuickCheck":true},
        "dirty":true,"status":"$status","run":$run,"commit":"a","counts":{"passed":1,"failed":0,"pending":0},
        "checks":[{"name":"DAILY_FLIP_MATCH","group":"game","status":"$status","source":"PRODUCTION",
        "prerequisites":["FLIP_MATCH"],"progressBefore":"1","progressTarget":"6"}],"facts":[],"elapsed":0.1,"unverified":[]}
        JSON
        printf '{"event":"report","message":"scope","path":"%s/report.json","status":"%s"}\n' "$dir" "$status"
        """#
        try Data(stub.utf8).write(to: script)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let target = try XCTUnwrap(ProjectTarget(adb: "adb", serial: "demo", package: AndroidPackage(id: "qa.demo", uid: "12345")))
        let qa = QAWorkspace()
        qa.configure(root, package: target.packageID)
        qa.choose(.taskAPI)
        let code = "DAILY_FLIP_MATCH"
        XCTAssertNil(qa.approval(for: target, singleCode: code))
        qa.run(target: target, build: nil, readListOnly: true)
        for _ in 0..<250 where qa.busy || qa.current == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(qa.error)
        let initial = try XCTUnwrap(qa.current)
        let plain = try XCTUnwrap(qa.approval(for: target, singleCode: code))
        XCTAssertEqual(plain.task, ["task", "run", code, "--single"])
        XCTAssertFalse(plain.withPrerequisites)
        XCTAssertNil(qa.approval(for: target, singleCode: "OTHER"))
        XCTAssertNil(qa.approval(for: target, singleCode: "../game"))
        qa.withPrerequisites = true
        let prepared = try XCTUnwrap(qa.approval(for: target, singleCode: code))
        XCTAssertNotEqual(plain, prepared)
        XCTAssertTrue(prepared.flags.contains("--with-prerequisites"))
        XCTAssertNotEqual(prepared, qa.approval(for: target))
        qa.run(target: target, build: nil, confirmed: plain)
        XCTAssertFalse(qa.busy)
        XCTAssertNotNil(qa.error)
        qa.run(target: target, build: nil, confirmed: prepared)
        for _ in 0..<250 where qa.busy || qa.current == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(qa.error)
        XCTAssertTrue(qa.current?.report.taskAPI == true)
        XCTAssertEqual(qa.current?.report.run?.singleTask, code)
        XCTAssertEqual(qa.lastTaskList, initial.id)
        XCTAssertTrue(qa.current?.report.run?.summary?.contains("前置补齐") == true)
        qa.openReport(initial.id)
        for _ in 0..<150 where qa.current?.imported != true { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(qa.approval(for: target, singleCode: code))
    }

    func testDurationGapsUseNextGameMilestoneAndUpdatedSharedSeconds() throws {
        func row(_ name: String, _ seconds: String, _ goal: String, _ hint: String, status: String = "WAITING",
                 receipt: Bool = false, detail: String? = nil) throws -> QAReport.Check {
            let json: [String: Any] = ["name": name, "source": "PRODUCTION", "group": "node", "status": status,
                "progressBefore": "0", "progressAfter": seconds, "progressTarget": goal,
                "condition": hint, "claim": false, "report": receipt, "receipts": [],
                "detail": detail ?? (name.hasPrefix("HOME_") ? "当前不可执行，GO，进度 0/5400" : "当前没有可领取节点")]
            return try JSONDecoder().decode(QAReport.Check.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let game = try row("GAME_TIME", "0", "3600", "时长由服务端确认，下一档 60 秒")
        XCTAssertEqual(game.durationGap?.sample, "GAME_TIME:0:60")
        XCTAssertTrue(game.apiSummary?.contains("未发起上报") == true)
        let wifi = try row("WIFI_CONNECT_60_MIN", "2973", "3600", "下一档 3600 秒")
        XCTAssertEqual(wifi.durationGap?.sample, "WIFI_CONNECT_60_MIN:2973:3600")
        XCTAssertTrue(wifi.copyText.contains("还差 10 分 27 秒"))
        let home = try row("HOME_CHARGE_90_MIN_REWARD", "0", "5400", "旧充电计时已停用，等待服务端解锁")
        XCTAssertTrue(home.apiSummary?.contains("旧计时已停用") == true)
        XCTAssertNil(try row("GAME_TIME", "0", "3600", "未开放").durationGap)
        XCTAssertNil(try row("GAME_TIME", "90", "3600", "下一档 120 秒", detail: "需完成广告").durationGap)
        XCTAssertNil(try row("GAME_TIME", "90", "3600", "下一档 120 秒", status: "LISTED", detail: "GET").durationGap)
        XCTAssertNotNil(try row("WIFI_CONNECT_60_MIN", "2973", "3600", "下一档 3600 秒", status: "LISTED", detail: "LOCKED").durationGap)
        XCTAssertEqual(try row("WIFI_CONNECT_60_MIN", "3633", "3600", "", status: "LISTED", detail: "GET").apiSummary, "已达标  ·  可单项上报")
        XCTAssertNil(try row("GAME_TIME", "0", "3600", "下一档 60 秒", receipt: true).durationGap)
        XCTAssertNil(try row("GAME_TIME", "60", "3600", "下一档 60 秒").durationGap)
        XCTAssertNil(try row("WIFI_CONNECT_90_MIN", "1", "3600", "下一档 3600 秒").durationGap)
        XCTAssertNil(try row("WIFI_CONNECT_60_MIN", "0", "3600", "下一档 3600 秒", status: "PASSED").durationGap)
        XCTAssertNil(try row("HOME_CHARGE_TRACKER", "0", "3600", "旧充电计时已停用").durationGap)
    }

    @MainActor func testLocalDurationReportRoundTrip() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["LCQA_INTEGRATION_ROOT"], let report = env["LCQA_DURATION_REPORT"] else {
            throw XCTSkip("Requires a trusted checkout and a local task report with pending duration checks")
        }
        let qa = QAWorkspace()
        let origin = try XCTUnwrap(QARecord.load(file: URL(fileURLWithPath: report)))
        qa.configure(URL(fileURLWithPath: root), package: origin.report.packageID)
        for _ in 0..<100 where qa.history.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        qa.selection = origin.id
        qa.choose(.taskAPI)
        let samples = qa.pendingDurations
        XCTAssertFalse(samples.isEmpty)
        guard !samples.isEmpty else { return }
        qa.withPrerequisites = true
        qa.registerAds = true
        qa.simulateDurations(build: nil)
        XCTAssertTrue(qa.busy)
        XCTAssertFalse(qa.registerAds)
        XCTAssertFalse(qa.deviceRequired)
        let deadline = Date().addingTimeInterval(180)
        while (qa.busy || (qa.selection == nil && qa.error == nil)) && Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertNil(qa.error)
        XCTAssertEqual(qa.durationOrigin, origin.id)
        let result = try XCTUnwrap(qa.current?.report)
        XCTAssertNil(result.device)
        XCTAssertFalse(result.taskAPI)
        XCTAssertEqual(result.title, "task run duration")
        XCTAssertEqual(result.checks.map(\.name), samples.map(\.name))
        XCTAssertEqual(result.counts.passed, samples.count)
        XCTAssertTrue(result.checks.allSatisfy { !$0.isTaskEntry && $0.receipts?.count == 2 &&
            $0.source == "JVM" && $0.apiSummary?.contains("模拟上报和领奖通过") == true })
        XCTAssertTrue(qa.pendingDurations.isEmpty)
        qa.selection = origin.id
        XCTAssertNil(qa.durationOrigin)
    }

    func testCopyIncludesFullIdentifiersConditionsStagesAndSanitizedReceipts() throws {
        let raw = #"""
        {"name":"WIFI_CONNECT_60_MIN","group":"node","source":"PRODUCTION","status":"PASSED","report":true,
        "claim":true,"currentClaim":true,"prerequisites":["SOURCE"],"condition":"下一档 3600 秒","progressBefore":"0",
        "progressAfter":"3600","progressTarget":"3600","reward":"12.12345678","balance":"99.9","stages":[{"stage":"读取配置","ok":true}],
        "receipts":[{"action":"claim","requestRef":"abcdef123","offerRef":"offer123","httpStatus":200,"resultCode":200}]}
        """#
        let row = try JSONDecoder().decode(QAReport.Check.self, from: Data(raw.utf8))
        XCTAssertTrue(row.isTaskEntry)
        for text in ["WIFI_CONNECT_60_MIN", "SOURCE", "下一档 3600 秒", "0 → 3600 / 3600", "12.12345678",
                     "99.9", "读取配置", "abcdef123", "offer123", "HTTP 200", "业务码 200"] {
            XCTAssertTrue(row.copyText.contains(text), text)
        }
        for changed in [raw.replacingOccurrences(of: "PRODUCTION", with: "JVM"),
                        raw.replacingOccurrences(of: "WIFI_CONNECT_60_MIN", with: "../TEST"),
                        raw.replacingOccurrences(of: "PASSED", with: "NOT_CONFIGURED")] {
            XCTAssertFalse(try JSONDecoder().decode(QAReport.Check.self, from: Data(changed.utf8)).isTaskEntry)
        }
        XCTAssertEqual(QAPlan.task.arguments("ready", code: "", day: 1), ["task", "run", "--simulate-ready"])
    }

    func testOptionsPassTypedArgumentsOnly() {
        XCTAssertEqual(QAPlan.preset.arguments("verifying", code: "", day: 29), ["withdraw", "preset", "verifying", "--day", "29"])
        XCTAssertEqual(QAPlan.task.arguments("code", code: "TEN_CHESTS", day: 1), ["task", "run", "TEN_CHESTS"])
        for plan in QAPlan.allCases {
            for option in plan.options {
                XCTAssertFalse(plan.arguments(option.0, code: "A", day: 30).contains("--confirm-write"))
            }
        }
        let events = QAWorkspace.events("ignored\n{\"event\":\"progress\",\"message\":\"正在执行\",\"done\":1,\"total\":3}\n")
        XCTAssertEqual(events.first?.done, 1)
    }

    @MainActor func testServerConfirmationBindsTheSelectedDeviceEnvironmentAndTask() throws {
        let qa = QAWorkspace()
        qa.products = [QAProduct(id: "demo", package: "qa.demo", name: "Demo")]
        qa.productID = "demo"
        let package = AndroidPackage(id: "qa.demo", uid: "12345")
        let target = try XCTUnwrap(ProjectTarget(adb: "adb", serial: "phone", package: package))
        let other = try XCTUnwrap(ProjectTarget(adb: "adb", serial: "another", package: package))
        qa.choose(.server)
        XCTAssertEqual(qa.option, "list")
        XCTAssertFalse(qa.serverWrite)
        qa.option = "code"
        XCTAssertNil(qa.approval(for: target))
        qa.taskScope = QATaskScope(target: target, test: false, account: "A")
        let normal = try XCTUnwrap(qa.approval(for: target))
        XCTAssertEqual(normal.flags, ["--mode", "production", "--account", "A", "--confirm-write"])
        XCTAssertFalse(normal.registerAds)
        qa.registerAds = true
        let approved = try XCTUnwrap(qa.approval(for: target))
        XCTAssertNotEqual(normal, approved)
        XCTAssertEqual(approved.flags, normal.flags + ["--register-simulated-ads"])
        XCTAssertTrue(approved.registerAds)
        XCTAssertNil(qa.approval(for: other))
        qa.code = "OTHER"
        XCTAssertNotEqual(approved, qa.approval(for: target))
        qa.taskScope = QATaskScope(target: target, test: true, account: "B")
        XCTAssertFalse(qa.registerAds)
        qa.registerAds = true
        XCTAssertEqual(qa.approval(for: target)?.flags, ["--mode", "test", "--account", "B",
                                                       "--confirm-write", "--register-simulated-ads"])
        qa.option = "list"
        XCTAssertNil(qa.approval(for: target))
    }

    @MainActor func testCurrentEnvironmentListIsReadOnlyAndPreservesTheChosenTask() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("products/demo")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"productId":"demo","identity":{"appName":"Demo","applicationId":"qa.demo"}}"#.utf8)
            .write(to: folder.appendingPathComponent("product.json"))
        let script = root.appendingPathComponent("lcqa")
        let stub = #"""
        #!/bin/sh
        set -eu
        test "$1 $2" = "task list"
        case " $* " in *" --confirm-write "*|*" --register-test-ads "*|*" --register-simulated-ads "*) exit 9 ;; esac
        case " $* " in *" --mode device "*) ;; *) exit 8 ;; esac
        dir="$PWD/outputs/lcqa/demo/run"
        mkdir -p "$dir"
        cat > "$dir/report.json" <<'EOF'
        {"schema":1,"product":"demo","packageID":"qa.demo","version":"1","title":"task list list","created":"2026-12-17T11:00:00",
        "device":{"device":"phone","environment":"production"},"state":{"test":false,"account":"demo-scope"},
        "dirty":true,"status":"LISTED","commit":"a","counts":{"passed":0,"failed":0,"pending":0,"listed":1},
        "checks":[{"name":"TEN_CHESTS","status":"LISTED","source":"PRODUCTION"}],"facts":[],"elapsed":0.1,"unverified":[]}
        EOF
        printf '{"event":"report","message":"scope","path":"%s/report.json","status":"LISTED"}\n' "$dir"
        """#
        try Data(stub.utf8).write(to: script)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let target = try XCTUnwrap(ProjectTarget(adb: "adb", serial: "demo", package: AndroidPackage(id: "qa.demo", uid: "12345")))
        let qa = QAWorkspace()
        qa.configure(root, package: target.packageID)
        qa.choose(.server)
        qa.option = "code"
        qa.run(target: target, build: nil, readListOnly: true)
        for _ in 0..<250 where qa.busy || qa.current == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(qa.error)
        XCTAssertEqual(qa.option, "code")
        XCTAssertEqual(qa.current?.report.counts.listed, 1)
        XCTAssertEqual(qa.taskScope?.mode, "production")
        XCTAssertEqual(qa.taskScope?.account, "demo-scope")
        qa.run(target: target, build: nil)
        XCTAssertFalse(qa.busy)
        XCTAssertNotNil(qa.error)
    }

    @MainActor func testOncePlanReadsBeforeWritingAndKeepsReceiptsInHistory() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("products/demo")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"productId":"demo","identity":{"appName":"Demo","applicationId":"qa.demo"}}"#.utf8)
            .write(to: folder.appendingPathComponent("product.json"))
        let script = root.appendingPathComponent("lcqa")
        let stub = #"""
        #!/bin/sh
        set -eu
        case "$*" in
        "task list --json --product demo --adb adb --serial demo --uid 12345 --mode device")
            run=1; title="task list list"; status=LISTED; extra='"listed":1'
            checks='[{"name":"A","status":"LISTED","source":"TEST"}]' ;;
        "task run --once-per-task --json --product demo --adb adb --serial demo --uid 12345 --mode test --account demo-scope --confirm-write")
            run=2; title="task run once"; status=PASS; extra='"listed":0'
            checks='[{"name":"A","status":"PASSED","source":"TEST","report":true,"claim":true,"currentClaim":true,"reward":"0.00000000","receipts":[{"action":"claim","httpStatus":200,"resultCode":200,"status":"CLAIMED","requestRef":"hash1","offerRef":"hash2","reward":"0.00000000"}]}]' ;;
        *) exit 9 ;;
        esac
        dir="$PWD/outputs/lcqa/demo/$run"
        mkdir -p "$dir"
        cat > "$dir/report.json" <<EOF
        {"schema":1,"product":"demo","packageID":"qa.demo","version":"1","title":"$title","created":"2026-12-17T11:00:00",
        "device":{"device":"phone","environment":"test"},"state":{"test":true,"account":"demo-scope"},
        "run":{"newReports":1,"newClaims":1,"recovered":0,"before":"2","after":"2"},
        "dirty":true,"status":"$status","commit":"a","counts":{"passed":1,"failed":0,"pending":0,$extra},
        "checks":$checks,"facts":[],"elapsed":0.1,"unverified":[]}
        EOF
        printf '{"event":"report","message":"scope","path":"%s/report.json","status":"%s"}\n' "$dir" "$status"
        """#
        try Data(stub.utf8).write(to: script)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let target = try XCTUnwrap(ProjectTarget(adb: "adb", serial: "demo", package: AndroidPackage(id: "qa.demo", uid: "12345")))
        let qa = QAWorkspace()
        qa.configure(root, package: target.packageID)
        qa.choose(.taskAPI)
        XCTAssertTrue(qa.deviceRequired && qa.serverWrite)
        XCTAssertNil(qa.approval(for: target))
        qa.run(target: target, build: nil, readListOnly: true)
        for _ in 0..<250 where qa.busy || qa.current == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(qa.error)
        let approval = try XCTUnwrap(qa.approval(for: target))
        XCTAssertEqual(approval.task, ["task", "run", "--once-per-task"])
        qa.run(target: target, build: nil)
        XCTAssertFalse(qa.busy)
        XCTAssertNotNil(qa.error)
        qa.run(target: target, build: nil, confirmed: approval)
        for _ in 0..<250 where qa.busy || qa.current == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(qa.error)
        let report = try XCTUnwrap(qa.current?.report)
        XCTAssertEqual(report.label, "任务接口 · 每项一次")
        XCTAssertTrue(report.run?.summary?.contains("确认领奖 1 项") == true)
        let row = try XCTUnwrap(report.checks.first)
        XCTAssertTrue(row.apiSummary?.contains("0.00000000 金币") == true)
        XCTAssertTrue(row.searchable.contains("CLAIMED") && row.searchable.contains("hash2"))
        XCTAssertEqual(qa.history.count, 2)
        qa.choose(.server)
        qa.option = "all"
        XCTAssertNotEqual(approval, qa.approval(for: target))
    }

    @MainActor func testUnpassedRetryBindsPhoneRunAndCanContinueOnlyTheRemainingItems() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("products/demo")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"productId":"demo","identity":{"appName":"Demo","applicationId":"qa.demo"}}"#.utf8)
            .write(to: folder.appendingPathComponent("product.json"))
        let script = root.appendingPathComponent("lcqa")
        let stub = #"""
        #!/bin/sh
        set -eu
        original=6a464ce6-3517-4696-9378-bdbae4cfa2b7
        next=66baad86-9348-4c92-b8a3-39c45ff00786
        case "$*" in
        "task list --json --product demo --adb adb --serial demo --uid 12345 --mode device")
            id=1; title="task list list"; status=LISTED; run=list; prior=$original; count=36; legacy=false; exitcode=0 ;;
        "task retry --unpassed --run-id $original --json --product demo --adb adb --serial demo --uid 12345 --mode production --account demo-scope --confirm-write --register-simulated-ads")
            id=2; title="task retry unpassed"; status=PARTIAL; run=$next; prior=$next; count=1; legacy=false; exitcode=2 ;;
        *) exit 9 ;;
        esac
        dir="$PWD/outputs/lcqa/demo/$id"
        mkdir -p "$dir"
        cat > "$dir/report.json" <<JSON
        {"schema":1,"product":"demo","packageID":"qa.demo","version":"1","title":"$title","created":"2026-12-17T11:00:00",
        "device":{"device":"phone","environment":"production","uid":12345},"state":{"test":false,"account":"demo-scope","taskApiRetry":true},
        "run":{"run":"$run","retry":{"run":"$prior","count":$count,"legacy":$legacy}},
        "dirty":true,"status":"$status","commit":"a","counts":{"passed":0,"failed":0,"pending":1},
        "checks":[{"name":"A","status":"WAITING","source":"PRODUCTION"}],"facts":[],"elapsed":0.1,"unverified":[]}
        JSON
        printf '{"event":"report","message":"scope","path":"%s/report.json","status":"%s"}\n' "$dir" "$status"
        exit "$exitcode"
        """#
        try Data(stub.utf8).write(to: script)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let package = AndroidPackage(id: "qa.demo", uid: "12345")
        let target = try XCTUnwrap(ProjectTarget(adb: "adb", serial: "demo", package: package))
        let other = try XCTUnwrap(ProjectTarget(adb: "adb", serial: "different", package: package))
        let qa = QAWorkspace()
        qa.configure(root, package: target.packageID)
        qa.choose(.taskAPI)
        XCTAssertNil(qa.approval(for: target, retryOnly: true))
        qa.run(target: target, build: nil, readListOnly: true)
        for _ in 0..<250 where qa.busy || qa.current == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        let plain = try XCTUnwrap(qa.approval(for: target, retryOnly: true))
        XCTAssertFalse(plain.registerAds)
        qa.registerAds = true
        let approval = try XCTUnwrap(qa.approval(for: target, retryOnly: true))
        XCTAssertNotEqual(plain, approval)
        XCTAssertEqual(approval.retry?.count, 36)
        XCTAssertNotEqual(approval, qa.approval(for: target))
        XCTAssertNil(qa.approval(for: other, retryOnly: true))
        XCTAssertTrue(approval.flags.contains("--register-simulated-ads"))
        let file = try XCTUnwrap(qa.current?.id)
        let text = try String(contentsOf: file, encoding: .utf8)
        func report(_ value: String) throws -> QAReport {
            try JSONDecoder().decode(QAReport.self, from: Data(value.utf8))
        }
        let legacy = try report(text.replacingOccurrences(of: #""legacy":false"#, with: #""legacy":true"#))
        XCTAssertNil(legacy.retryCandidate(history: []))
        let old = text.replacingOccurrences(of: "task list list", with: "task run once")
            .replacingOccurrences(of: #""run":"list""#, with: #""run":"6a464ce6-3517-4696-9378-bdbae4cfa2b7""#)
        XCTAssertEqual(legacy.retryCandidate(history: [QARecord(id: file, report: try report(old))])?.count, 36)
        for key in ["demo-scope", "phone", "production", "12345", "task run once"] {
            let foreign = old.replacingOccurrences(of: key, with: "11111")
            XCTAssertNil(legacy.retryCandidate(history: [QARecord(id: file, report: try report(foreign))]))
        }
        qa.run(target: target, build: nil, confirmed: approval)
        for _ in 0..<250 where qa.busy || qa.current == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(qa.current?.report.label, "任务接口 · 重试未通过")
        XCTAssertEqual(qa.retry?.count, 1)
        XCTAssertNotEqual(approval, qa.approval(for: target, retryOnly: true))
        qa.run(target: target, build: nil, confirmed: approval)
        XCTAssertFalse(qa.busy)
        XCTAssertNotNil(qa.error)
        qa.taskScope = nil
        XCTAssertNil(qa.retry)
        XCTAssertNil(qa.approval(for: target, retryOnly: true))
    }

    func testSimulationAuthorizationIsVisibleOnAllTaskReports() throws {
        for body in [#"{"simulatedAdsAuthorized":true,"newReports":2}"#,
                     #"{"simulatedAdsAuthorized":true,"newReports":2,"newClaims":1,"recovered":0}"#] {
            let run = try JSONDecoder().decode(QAReport.TaskRun.self, from: Data(body.utf8))
            XCTAssertTrue(run.summary?.contains("已授权模拟广告登记") == true)
        }
        let old = try JSONDecoder().decode(QAReport.TaskRun.self, from: Data(#"{"newReports":2}"#.utf8))
        XCTAssertNil(old.summary)
    }

    func testRecoveryAndReportOnlyCannotBeShownAsNewClaims() throws {
        func row(_ detail: String) throws -> QAReport.Check {
            let text = #"{"name":"A","source":"TEST","report":true,"receipts":[],"# + detail + "}"
            return try JSONDecoder().decode(QAReport.Check.self, from: Data(text.utf8))
        }
        XCTAssertEqual(try row(#""status":"PASSED","claim":false"#).apiSummary, "已上报  ·  无金币订单")
        XCTAssertEqual(try row(#""status":"FAILED","claim":false"#).apiSummary, "已上报  ·  领奖待确认")
        let old = try row(#""status":"WAITING","claim":true,"reportOrigin":"recovery_or_prior","reward":"29""#)
        XCTAssertTrue(old.apiSummary?.hasPrefix("历史恢复") == true)
        let unknown = try row(#""status":"WAITING","claim":false,"reportOrigin":"unconfirmed""#)
        XCTAssertEqual(unknown.apiSummary, "缺少本轮上报回执")
        let replay = try JSONDecoder().decode(QAReport.Receipt.self, from: Data(
            #"{"action":"claim","requestRef":"request","status":"CLAIMED","idempotent":true}"#.utf8))
        XCTAssertTrue(replay.summary.contains("幂等重放"))
    }

    @MainActor func testOnlyCurrentProductAndRunAreShown() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let product = QAProduct(id: "demo", package: "qa.demo", name: "Demo")
        let folder = dir.appendingPathComponent("outputs/lcqa/demo/1")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let report = """
        {"schema":1,"product":"demo","packageID":"qa.demo","version":"1","title":"acceptance","created":"2026-12-16T19:30:00",
        "dirty":false,"status":"PASS","commit":"abcdef","counts":{"passed":1,"failed":0,"pending":0},
        "checks":[{"name":"check","status":"PASS","source":"JVM"}],"facts":[],"elapsed":0.5,"unverified":["SDK"]}
        """
        try Data(report.utf8).write(to: folder.appendingPathComponent("report.json"))
        let qa = QAWorkspace()
        qa.history = QARecord.history(root: dir, product: product)
        XCTAssertEqual(qa.history.count, 1)
        let shot = folder.appendingPathComponent("01-check.png")
        try Data([0]).write(to: shot)
        XCTAssertNotNil(qa.preview("01-check.png", in: folder))
        XCTAssertNil(qa.preview("../01-check.png", in: folder))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("02-link.png"),
                                                  withDestinationURL: dir.appendingPathComponent("private.png"))
        XCTAssertNil(qa.preview("02-link.png", in: folder))
        qa.selection = dir.appendingPathComponent("missing")
        XCTAssertNil(qa.current)
        qa.selection = qa.history[0].id
        XCTAssertEqual(qa.current?.report.counts.passed, 1)
        let external = QAWorkspace()
        external.openReport(folder.appendingPathComponent("report.json"))
        for _ in 0..<100 where external.current == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(external.current?.report.packageID, "qa.demo")
        XCTAssertNil(external.root)
        XCTAssertNil(external.product)
        let failed = report.replacingOccurrences(of: #""status":"PASS""#, with: #""status":"FAIL""#)
            .replacingOccurrences(of: #""dirty":false"#, with: #""device":{"device":"phone"},"dirty":false"#)
        try Data(failed.utf8).write(to: folder.appendingPathComponent("report.json"))
        let incomplete = try XCTUnwrap(QARecord.load(file: folder.appendingPathComponent("report.json")))
        XCTAssertEqual(incomplete.report.status, "FAIL")
        XCTAssertNil(incomplete.report.device?.environment)
        XCTAssertTrue(QARecord.history(root: dir, product: .init(id: "demo", package: "wrong", name: "")).isEmpty)
    }

    @MainActor func testLiveRunnerBindsNewReport() async throws {
        guard let path = ProcessInfo.processInfo.environment["LCQA_INTEGRATION_ROOT"] else {
            throw XCTSkip("Set LCQA_INTEGRATION_ROOT to a trusted checkout to run local Debug tests.")
        }
        let qa = QAWorkspace()
        qa.configure(URL(fileURLWithPath: path), package: "com.charge.cash.rewards")
        let product = try XCTUnwrap(qa.product)
        let earlier = Set(QARecord.history(root: URL(fileURLWithPath: path), product: product).map(\.id))
        qa.choose(.withdrawal)
        qa.run(target: nil, build: nil)
        XCTAssertTrue(qa.busy)
        let deadline = Date().addingTimeInterval(240)
        while (qa.busy || (qa.selection == nil && qa.error == nil)) && Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertNil(qa.error)
        let current = try XCTUnwrap(qa.current)
        XCTAssertFalse(earlier.contains(current.id))
        XCTAssertEqual(current.report.status, "PASS")
        XCTAssertEqual(current.report.title, "withdraw run")
        XCTAssertTrue(current.report.showStepsFirst)
        XCTAssertEqual(current.report.facts.count, 14)
        XCTAssertEqual(current.report.facts.last?.name, "paid_after_reopen")
    }

    @MainActor func testPanelLayout() async throws {
        let qa = QAWorkspace()
        let env = ProcessInfo.processInfo.environment
        if let project = env["LCQA_PREVIEW_ROOT"] {
            qa.configure(URL(fileURLWithPath: project), package: "com.charge.cash.rewards")
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertNotNil(qa.current)
        } else {
            qa.root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        }
        for mode in [ColorScheme.light, .dark] {
            let palette = AppTheme.system.palette(for: mode)
            let target = ProjectTarget(adb: "adb", serial: "preview", package: AndroidPackage(id: "com.charge.cash.rewards", uid: "12345"))
            let view = QAWorkspaceView(qa: qa, palette: palette, target: target, build: nil).environment(\.colorScheme, mode)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 675),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: mode == .light ? .aqua : .darkAqua)
            window.contentView = host
            defer { window.contentView = nil }
            try await Task.sleep(nanoseconds: 250_000_000)
            if qa.current?.report.taskAPI == true {
                qa.choose(.taskAPI)
                if env["LCQA_PREVIEW_RETRY"] == "1" {
                    let previous = qa.current?.id
                    qa.run(target: target, build: nil, readListOnly: true)
                    for _ in 0..<250 where qa.busy || qa.current == nil { try await Task.sleep(nanoseconds: 10_000_000) }
                    qa.selection = previous
                    XCTAssertNotNil(qa.approval(for: target, retryOnly: true))
                }
            } else if let record = qa.history.first(where: { $0.report.title == "ui withdraw" && $0.report.status == "PASS" }) {
                qa.selection = record.id
                qa.choose(.ui)
                qa.option = "withdraw"
            }
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width, 750)
            if let dir = env["LCQA_PREVIEW_DIR"] {
                try await Task.sleep(nanoseconds: 180_000_000)
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(mode == .light ? "light.png" : "dark.png"))
            }
        }
    }
}
