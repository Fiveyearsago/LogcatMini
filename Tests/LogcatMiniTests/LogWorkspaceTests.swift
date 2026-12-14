import XCTest
import SwiftUI
import AppKit
import LogcatCore
@testable import LogcatMini

final class LogWorkspaceTests: XCTestCase {
    private func sample() -> [LogEntry] {
        let lines = [
            "10:24:10.000 I Reward: 第一次点击领取 trace_id=A71",
            "10:24:10.038 I Http: POST /reward/claim trace_id=A71",
            #"10:24:10.189 I Http: HTTP 200 {"code":"OK","coins":50} trace_id=A71"#,
            "10:24:10.193 I Reward: 领取成功，增加 50 金币 trace_id=A71",
            "10:24:15.240 I Reward: 第二次点击领取 trace_id=A72",
            "10:24:15.268 I Http: POST /reward/claim trace_id=A72",
            "10:24:15.321 E Feed: 首页推荐请求超时 trace_id=B29",
            #"10:24:15.445 W Http: HTTP 200 {"code":"DAILY_LIMIT"} trace_id=A72"#,
            "10:24:15.451 E Reward: 领取失败 result=rejected trace_id=A72",
            "10:24:15.472 I Toast: 提示明天再来 trace_id=A72"
        ]
        return lines.enumerated().map { i, line in
            LogParser.parse("2026-12-12 " + line.replacingOccurrences(of: " ", with: " 2568 2569 ", range: line.range(of: " ")), id: UInt64(i+1))!
        }
    }
    @MainActor private func model() -> LogViewModel {
        let key = "LogWorkspaceTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: key)!
        let model = LogViewModel(defaults: defaults)
        model.adbPath = nil
        addTeardownBlock { defaults.removePersistentDomain(forName: key) }
        return model
    }
    @MainActor func testScopeContextTraceAndReturn() async throws {
        let m = model(), sample = sample()
        defer { m.shutdown() }
        m.ingest(sample)
        m.only("Reward")
        let old = m.currentFilter
        XCTAssertEqual(m.visible.map(\.id), [1,4,5,9])
        m.selectedLog = sample[8]
        m.showContext(sample[8], radius: 4)
        XCTAssertEqual(m.displayed.map(\.id), [5,6,7,8,9,10])
        XCTAssertEqual(m.visible.map(\.id), [1,4,5,9])
        m.showTrace(sample[8])
        for _ in 0..<100 where m.analyzing { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(m.displayed.map(\.id), [5,6,8,9,10])
        XCTAssertEqual(m.matchingErrors, [9])
        XCTAssertTrue(m.endInspection())
        XCTAssertEqual(m.currentFilter, old)
        XCTAssertEqual(m.selectedLog?.id, 9)
        XCTAssertTrue(m.follow)
        m.mark(sample[4]); XCTAssertEqual(m.visible.map(\.id), [5,9])
        m.exclude("Feed"); m.only(nil)
        XCTAssertFalse(m.visible.contains { $0.tag == "Feed" })
        m.include("Feed"); m.unmark()
        XCTAssertEqual(m.visible, sample)
        m.moveError(1); XCTAssertEqual(m.selectedLog?.id, 7)
        m.moveError(1); XCTAssertEqual(m.selectedLog?.id, 9)
        m.moveError(-1); XCTAssertEqual(m.selectedLog?.id, 7)
        m.showTrace(sample[8]); m.clear()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(m.displayed.isEmpty); XCTAssertTrue(m.scope.empty); XCTAssertNil(m.inspection)
    }
    @MainActor func testPausedRangesAndCacheIsolation() {
        let m = model(), rows = sample()
        defer { m.shutdown() }
        m.activateDevice("one"); m.selectPackage("app", startCapture: false)
        let key = m.sessionID
        m.ingest(Array(rows.prefix(6))); m.togglePause(); m.ingest(Array(rows.suffix(4)))
        m.showContext(rows[4]); XCTAssertEqual(m.displayed.count, 6)
        m.endInspection(); m.togglePause()
        m.mark(rows[4]); m.selectPackage("other", startCapture: false)
        XCTAssertTrue(m.scope.empty); XCTAssertEqual(m.snapshot(key)?.count, 10)
        m.selectPackage("app", startCapture: false)
        XCTAssertEqual(m.visible.first?.id, 5)
        m.activateDevice("two")
        XCTAssertTrue(m.visible.isEmpty)
        m.releaseCache(key); XCTAssertNil(m.snapshot(key))
        m.setAlias("主机", serial: "one")
        XCTAssertEqual(m.alias("one", original: "Pixel"), "主机 · Pixel")
        XCTAssertEqual(m.alias("two", original: "Pixel"), "Pixel")
    }
    @MainActor func testBacklogMarkAndRecordingAssociation() async throws {
        let m = model(), other = model(), archive = LogArchive()
        defer { m.shutdown(); other.shutdown(); archive.logs.shutdown() }
        m.activateDevice("phone")
        let session = UUID()
        m.captureInbox.reset(session)
        m.captureInbox.receive(Array(repeating: sample()[0].raw, count: 2001), session: session)
        m.mark(nil); m.flush()
        XCTAssertGreaterThan(m.backlog, 0)
        XCTAssertTrue(m.visible.isEmpty)
        m.captureInbox.receive([sample()[3].raw], session: session)
        m.flush(limit: nil)
        XCTAssertEqual(m.visible.map(\.id), [2002]); XCTAssertEqual(m.backlog, 0)
        let capture = CaptureRecord(id: UUID(), kind: .recording, url: URL(fileURLWithPath: "/example.mp4"),
                                    createdAt: Date(), deviceName: "Test", serial: "phone", duration: 1)
        let key = m.sessionID
        m.activateDevice("other")
        archive.show(capture, offset: 0, session: key, android: m, ios: other)
        for _ in 0..<100 where archive.loading { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(archive.logs.totalCount, 2002)
        m.releaseCache(key); archive.show(capture, offset: 0, session: key, android: m, ios: other)
        XCTAssertNotNil(archive.error)
    }
    @MainActor func testProfileBoundaryAndInstallMarker() {
        let m = model(), rows = sample()
        defer { m.shutdown() }
        m.activateDevice("phone"); m.selectPackage("app", startCapture: false)
        m.ingest(rows); m.only("Reward")
        let original = m.sessionID
        m.bindAndroidUser("1010900")
        XCTAssertNotEqual(original, m.sessionID)
        XCTAssertTrue(m.visible.isEmpty); XCTAssertTrue(m.scope.empty)
        m.recordInstall(device: "phone", package: "other", info: "other-variant")
        m.recordInstall(device: "phone", package: "app", info: "app-debug")
        XCTAssertEqual(m.sessionMarks.map(\.info), ["app-debug"])
        m.bindAndroidUser("10900")
        XCTAssertEqual(m.sessionID, original)
        XCTAssertEqual(m.visible.map(\.id), [1,4,5,9])
    }

    @MainActor func testLargeExportUsesOriginalSnapshotWhileSessionChanges() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".log")
        defer { try? FileManager.default.removeItem(at: url) }
        let m = model(), rows = sample()
        defer { m.shutdown() }
        m.activateDevice("original"); m.selectPackage("app", startCapture: false)
        var batch = Array(repeating: rows[0], count: 300_000)
        batch[0] = rows[3]; batch[299_999] = rows[8]
        let text = #"{"result":""# + String(repeating: "abcde", count: 2000) + #""}"#
        for i in stride(from: 500, to: batch.count, by: 1000) {
            batch[i].message = text; batch[i].raw = text
        }
        let plan = m.plan(batch)
        let start = Date()
        m.write(plan, to: url)
        XCTAssertNotNil(m.exportProgress)
        m.ingest(rows); m.activateDevice("second"); m.ingest([rows[3]])
        XCTAssertEqual(m.totalCount, 1)
        await m.waitForExport()
        let data = try Data(contentsOf: url)
        XCTAssertEqual(data.filter { $0 == 10 }.count, 300_001)
        XCTAssertTrue(data.starts(with: (plan.header + "\n" + rows[3].raw + "\n").utf8))
        XCTAssertTrue(String(decoding: data.suffix(180), as: UTF8.self).hasSuffix(rows[8].raw + "\n"))
        print("300k export with session switch: \(data.count) bytes; verification included \(Date().timeIntervalSince(start)) s")
    }

    @MainActor func testClipboardModePerDevice() {
        let defaultsID = UUID().uuidString, defaults = UserDefaults(suiteName: defaultsID)!
        defer { defaults.removePersistentDomain(forName: defaultsID) }
        let mirror = DeviceMirrorController(defaults: defaults)
        defer { mirror.stop() }
        let phone = AndroidDevice(id: "one", name: "Test", state: "device")
        mirror.connect(path: nil, device: phone)
        mirror.setManualClipboard(true)
        XCTAssertTrue(mirror.manualClipboard)
        mirror.connect(path: nil, device: AndroidDevice(id: "two", name: "Test", state: "device"))
        XCTAssertFalse(mirror.manualClipboard)
        mirror.connect(path: nil, device: phone)
        XCTAssertTrue(mirror.manualClipboard)
    }

    @MainActor func testConnectedCaptureTraceWhenRequested() async throws {
        guard let serial = ProcessInfo.processInfo.environment["LOGCAT_MINI_CAPTURE_QA"], let path = ADB.locate() else {
            throw XCTSkip("Opt in to capture synthetic entries from an authorized Android device")
        }
        let m = model()
        defer { m.shutdown() }
        let devices = AndroidDevice.parse(try await ADB.run(path: path, arguments: ["devices", "-l"]))
        guard devices.contains(where: { $0.id == serial && $0.ready }) else { throw XCTSkip("Device disconnected") }
        let stream = LogStream(), inbox = m.captureInbox, token = UUID()
        let trace = UUID().uuidString
        inbox.reset(token)
        try stream.start(path: path, serial: serial, uid: "2000", onLines: { batch in
            inbox.receive(batch.filter { $0.contains(trace) }, session: token)
        }, onExit: { _ in })
        defer { stream.stop() }
        for _ in 0..<5 {
            try await Task.sleep(nanoseconds: 200_000_000)
            for tag in ["MiniProbeA","MiniProbeB"] {
                _ = try await ADB.run(path: path, arguments: ["-s",serial,"shell","log","-t",tag,"trace_id=" + trace])
            }
            try await Task.sleep(nanoseconds: 180_000_000)
            m.flush()
            if m.totalCount >= 2 { break }
        }
        m.only("MiniProbeB")
        let selected = try XCTUnwrap(m.visible.first)
        m.showTrace(selected)
        for _ in 0..<100 where m.analyzing { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(Set(m.displayed.map(\.tag)), ["MiniProbeA","MiniProbeB"])
        XCTAssertTrue(m.endInspection()); XCTAssertTrue(m.displayed.allSatisfy { $0.tag == "MiniProbeB" })
    }

    @MainActor func testOpenLocalFileLeavesLiveModelUntouched() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".log")
        defer { try? FileManager.default.removeItem(at: url) }
        let live = model(), archive = LogArchive()
        defer { live.shutdown(); archive.logs.shutdown() }
        let rows = sample()
        live.ingest(rows); live.only("Reward")
        try live.plan(live.visible).write(to: url)
        archive.open(url)
        for _ in 0..<100 where archive.loading { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(archive.error)
        XCTAssertEqual(archive.logs.visible.map(\.raw), live.visible.map(\.raw))
        archive.logs.mark(archive.logs.visible.last)
        XCTAssertEqual(archive.logs.visible.count, 1)
        XCTAssertEqual(live.visible.count, 4)
        XCTAssertEqual(live.totalCount, 10)
    }

    @MainActor func testWorkspacePreview() async throws {
        guard let path = ProcessInfo.processInfo.environment["LOGCAT_MINI_UI_PREVIEW"] else { throw XCTSkip("Opt in to render synthetic logs") }
        let m = model(), entries = sample()
        let name = "Preview-" + UUID().uuidString, defaults = UserDefaults(suiteName: name)!
        let appearance = AppearanceSettings(defaults: defaults)
        defer { m.shutdown(); defaults.removePersistentDomain(forName: name) }
        appearance.theme = .nightfall
        m.adbPath = "/synthetic/adb"
        m.devices = AndroidDevice.parse("phone-01 device model:Pixel_9")
        m.activateDevice("phone-01")
        m.packages = AndroidPackage.parse("package:com.example.rewards uid:10001\npackage:com.example.reader uid:10002\npackage:com.example.demo uid:10003")
        m.selectPackage("com.example.rewards", startCapture: false)
        m.ingest(entries); m.running = true; m.only("Reward"); m.selectedLog = entries[8]
        let replay = RequestReplayStore(catalogURL: URL(fileURLWithPath: path).appendingPathComponent("mock.json"))
        let decrypt = LogSDecryptionStore()
        let view = VStack(spacing: 0) {
            WorkspaceTabBar(selectedTab: .constant(.android), appearance: appearance, title: "奖励测试 · com.example.rewards")
            ContentView(model: m, appearance: appearance, replay: replay, sDecrypt: decrypt) { _ in }
        }.environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1380, height: 850), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        defer { window.contentView = nil }
        for (label,w,h) in [("workspace",1380,850),("mirror",1040,640),("context",1210,760),("trace",1380,780)] {
            m.mirrorShown = label == "mirror"
            if label == "context" { m.showContext(entries[8]) }
            if label == "trace" { m.showTrace(entries[8]) }
            window.setContentSize(NSSize(width: w, height: h))
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 380_000_000)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(label + ".png"))
            XCTAssertLessThanOrEqual(host.fittingSize.width, CGFloat(w))
            let table = try XCTUnwrap(m.logTable)
            let message = table.column(withIdentifier: .init("message"))
            let time = table.column(withIdentifier: .init("time"))
            if label == "mirror" {
                XCTAssertLessThan(message, time)
                XCTAssertLessThan(table.rect(ofColumn: message).minX, 100)
            } else {
                XCTAssertLessThan(time, message)
            }
            if label == "trace" {
                XCTAssertEqual(m.displayed.count, 5)
                XCTAssertEqual(table.tableColumns[time].title, "相对时间")
            }
        }
    }
}
