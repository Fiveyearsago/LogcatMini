import XCTest
import SwiftUI
import AppKit
import LogcatCore
@testable import LogcatMini

final class QAWorkspaceTests: XCTestCase {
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
        qa.registerAds = true
        let approved = try XCTUnwrap(qa.approval(for: target))
        XCTAssertEqual(approved.flags, ["--mode", "production", "--account", "A", "--confirm-write"])
        XCTAssertFalse(approved.registerAds)
        XCTAssertNil(qa.approval(for: other))
        qa.code = "OTHER"
        XCTAssertNotEqual(approved, qa.approval(for: target))
        qa.taskScope = QATaskScope(target: target, test: true, account: "B")
        XCTAssertEqual(qa.approval(for: target)?.flags, ["--mode", "test", "--account", "B",
                                                       "--confirm-write", "--register-test-ads"])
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
        case " $* " in *" --confirm-write "*|*" --register-test-ads "*) exit 9 ;; esac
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
            if let record = qa.history.first(where: { $0.report.title == "ui withdraw" && $0.report.status == "PASS" }) {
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
