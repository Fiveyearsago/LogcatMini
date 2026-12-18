import XCTest
import SwiftUI
import AppKit
import LogcatCore
@testable import LogcatMini

final class QALocalDurationsTests: XCTestCase {
    private let target = ProjectTarget(adb: "adb", serial: "phone",
        package: AndroidPackage(id: "com.wificash.wifijoy.cash.me", uid: "10021"))!

    private func fixture() -> [String: Any] {
        var rows: [[String: Any]] = [
            ["kind": "game", "code": "GAME_TIME", "target": 60, "server": 0, "local": 59, "state": "GO"]
        ]
        for group in ["connect", "home"] {
            for t in [30, 60, 90] {
                let wifi = group == "connect"
                rows.append(["kind": group, "code": wifi ? "WIFI_CONNECT_\(t)_MIN" : "HOME_CHARGE_\(t)_MIN_REWARD",
                             "target": t * 60, "server": wifi ? 3813 : 0, "state": wifi ? "LOCKED" : "GO", "local": 5400])
            }
        }
        return ["version": 1, "uid": target.uid, "packageID": target.packageID, "test": false, "wifi": true,
                "product": "wifiPop", "day": "2026-12-17", "revision": UUID().uuidString, "rows": rows]
    }

    private func parse(_ input: [String: Any]) throws -> QALocalDurations {
        try QALocalDurations.parse(JSONSerialization.data(withJSONObject: input), target: target, product: "wifiPop")
    }

    private func mock(_ exchange: @escaping ([String: Any]) throws -> [String: Any]) -> ProjectBridge {
        ProjectBridge(target: target, adb: { args in
            if args.contains("get-current-user") { return "0" }
            if args.contains("run-as") { return "lcm_\(UUID()) \(UUID())\(UUID())" }
            return "48123"
        }, exchange: { _, _, data in
            let request = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(request["includeBeylaID"])
            XCTAssertNil(request["confirmWrite"])
            XCTAssertNil(request["registerTestAds"])
            return try JSONSerialization.data(withJSONObject: exchange(request))
        })
    }

    func testSharedValuesAndAllowedTargets() throws {
        let data = fixture()
        let parsed = try parse(data)
        XCTAssertEqual(parsed.kinds, [.game, .connect, .home])
        XCTAssertEqual(parsed.saved[1].sample?.sample, "WIFI_CONNECT_30_MIN:5400:1800")
        XCTAssertThrowsError(try QALocalDurations.Edit.save(.game, -1).value(in: parsed))
        XCTAssertThrowsError(try QALocalDurations.Edit.save(.game, 86401).value(in: parsed))
        for (key, value) in ["uid": 11, "packageID": "wrong.app", "product": "chargeJoy", "revision": "bad",
                             "day": "", "rows": []] as [String: Any] {
            var bad = data
            bad[key] = value
            XCTAssertThrowsError(try parse(bad))
        }
        for (key, value) in ["target": 1, "local": 0, "server": -1, "code": "HOME_CHARGE_TRACKER"] as [String: Any] {
            var bad = data
            var rows = try XCTUnwrap(data["rows"] as? [[String: Any]])
            rows[1][key] = value
            bad["rows"] = rows
            XCTAssertThrowsError(try parse(bad))
        }
    }

    func testEditsReadBackOnCurrentBackendWithoutTaskWriteCapability() async throws {
        var values = [String]()
        var data = fixture()
        let bridge = mock { request in
            let value = try XCTUnwrap(request["value"] as? String)
            values.append(value)
            XCTAssertEqual(request["action"] as? String, value == "durations" ? "qaRead" : "qaDuration")
            XCTAssertEqual(request["revision"] as? String, value == "durations" ? "" : data["revision"] as? String)
            data["revision"] = UUID().uuidString
            var rows = try XCTUnwrap(data["rows"] as? [[String: Any]])
            if value == "save:game:0" { rows[0]["local"] = 0 }
            if value == "reset" { for i in rows.indices { rows[i]["local"] = nil } }
            data["rows"] = rows
            return data
        }
        let read = try await bridge.localDurations(product: "wifiPop")
        XCTAssertFalse(read.test)
        let saved = try await bridge.editDurations(.save(.game, 0), snapshot: read)
        let checked = try await bridge.editDurations(.check, snapshot: saved)
        XCTAssertEqual(checked.rows.first?.local, 0)
        let reset = try await bridge.editDurations(.reset(nil), snapshot: checked)
        XCTAssertTrue(reset.saved.isEmpty)
        XCTAssertEqual(values, ["durations", "save:game:0", "check", "reset"])
    }

    @MainActor func testSavedValuesRoundTripAndBelowTargetDoesNotClaim() async throws {
        guard let root = ProcessInfo.processInfo.environment["LCQA_INTEGRATION_ROOT"] else { throw XCTSkip("Local checkout") }
        let qa = QAWorkspace()
        qa.configure(URL(fileURLWithPath: root), package: target.packageID)
        qa.choose(.taskAPI)
        qa.withPrerequisites = true
        qa.registerAds = true
        qa.verifySavedDurations(try parse(fixture()), only: nil, build: nil)
        XCTAssertTrue(qa.busy)
        XCTAssertFalse(qa.deviceRequired)
        XCTAssertFalse(qa.registerAds)
        XCTAssertFalse(qa.withPrerequisites)
        let deadline = Date().addingTimeInterval(150)
        while (qa.busy || (qa.selection == nil && qa.error == nil)) && Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertNil(qa.error)
        let report = try XCTUnwrap(qa.current?.report)
        XCTAssertNil(report.device)
        XCTAssertEqual(report.title, "task run saved")
        XCTAssertEqual(report.counts.passed, 6)
        XCTAssertEqual(report.checks.first?.apiSummary, "还差 1 秒，未上报、未领奖")
        XCTAssertTrue(report.checks.dropFirst().allSatisfy { $0.progressAfter == "5400" && $0.receipts?.count == 2 })
    }

    @MainActor func testLocalDurationPanel() async throws {
        let data = fixture()
        let bridge = mock { _ in data }
        for scheme in [ColorScheme.light, .dark] {
            let view = QALocalDurationView(bridge: bridge, product: "wifiPop") { _, _ in XCTFail("unexpected run") }
                .environment(\.colorScheme, scheme)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 604), styleMask: [.titled],
                                  backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            window.contentView = host
            defer { window.contentView = nil }
            try await Task.sleep(nanoseconds: 320_000_000)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 700)
            if let dir = ProcessInfo.processInfo.environment["LCQA_CLOCK_PREVIEW_DIR"] {
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                try XCTUnwrap(image.representation(using: .png, properties: [:])).write(
                    to: URL(fileURLWithPath: dir).appendingPathComponent(scheme == .light ? "clock-light.png" : "clock-dark.png"))
            }
        }
    }
}
