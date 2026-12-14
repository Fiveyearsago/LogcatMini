import XCTest
import LogcatCore
@testable import LogcatMini

final class AndroidPackageScopeTests: XCTestCase {
    private let packageID = "com.charge.cash.rewards"

    @MainActor func testPackageListAndCaptureRecheckUseCurrentAndroidUser() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let adb = root.appendingPathComponent("adb")
        let script = #"""
        #!/usr/bin/python3
        import json, pathlib, re, sys, time
        root = pathlib.Path(__file__).parent
        args = sys.argv[1:]
        if args == ['devices', '-l']:
            print('List of devices attached\nphone device model:QA')
        elif 'package' in args:
            with (root/'queries').open('a') as output:
                output.write(json.dumps(args) + '\n')
            scoped = any(args[i:i+2] == ['--user', 'current'] for i in range(len(args)-1))
            uid = (root/'uid').read_text().strip() if scoped else '10969,1010969,1110969'
            print('package:com.charge.cash.rewards uid:' + uid)
        else:
            match = re.search(r'--uid=(\d+)', args[-1])
            uid = match[1] if match else 'all'
            (root/'capture').write_text(uid)
            print('2026-12-10 10:00:00.001 123 123 I QA: uid=' + uid, flush=True)
            time.sleep(15)
        """#
        try script.write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
        try "10969".write(to: root.appendingPathComponent("uid"), atomically: true, encoding: .utf8)
        let model = model(); defer { model.shutdown() }
        model.activateDevice("phone"); model.selectPackage(packageID, startCapture: false)
        model.devices = AndroidDevice.parse("phone device model:QA")
        model.adbPath = adb.path

        await model.refreshPackages()
        let package = try XCTUnwrap(model.package)
        XCTAssertEqual(package.uid, "10969")
        XCTAssertFalse(model.selectedPackageUnavailable); XCTAssertTrue(model.canStart); XCTAssertTrue(model.running)
        try await waitUntil { (try? String(contentsOf: root.appendingPathComponent("capture"))) == "10969" }

        // A foreground-user change must rebind capture to that user's app UID.
        try "1010969".write(to: root.appendingPathComponent("uid"), atomically: true, encoding: .utf8)
        await model.refreshDevices()
        try await waitUntil { (try? String(contentsOf: root.appendingPathComponent("capture"))) == "1010969" }
        XCTAssertEqual(model.package?.uid, "1010969"); XCTAssertTrue(model.running); XCTAssertNil(model.errorMessage)

        model.includeSystem = true
        await model.refreshPackages()
        let lines = try String(contentsOf: root.appendingPathComponent("queries")).split(whereSeparator: \.isNewline)
        let queries = try lines.map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) }
        XCTAssertEqual(queries.count, 3)
        for query in queries {
            let index = try XCTUnwrap(query.firstIndex(of: "--user"))
            XCTAssertEqual(query[index + 1], "current")
        }
        XCTAssertTrue(queries[0].contains("-3"))
        XCTAssertEqual(queries[1].last, packageID)
        XCTAssertFalse(queries[2].contains("-3"))
    }

    @MainActor func testConnectedMultiUserPhoneCanCaptureSelectedApplication() async throws {
        guard let serial = ProcessInfo.processInfo.environment["LOGCAT_MINI_PACKAGE_SCOPE_DEVICE"] else {
            throw XCTSkip("Opt in to read logs from an explicitly selected Android phone")
        }
        let model = model(); defer { model.shutdown() }
        let adb = try XCTUnwrap(ADB.locate())
        model.activateDevice(serial); model.selectPackage(packageID, startCapture: false)
        model.devices = AndroidDevice.parse(try await ADB.run(path: adb, arguments: ["devices", "-l"]))
        model.adbPath = adb
        await model.refreshPackages()
        XCTAssertNotNil(model.package); XCTAssertTrue(model.canStart); XCTAssertTrue(model.running)
        XCTAssertNil(model.errorMessage)
        model.begin()
        try await waitUntil { model.totalCount > 0 }
        XCTAssertFalse(model.visible.isEmpty)
        print("Android current-user capture: \(model.totalCount) records, uid=\(model.package?.uid ?? "missing")")
    }

    @MainActor private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for Android log capture")
    }

    @MainActor private func model() -> LogViewModel {
        let name = "AndroidPackageScopeTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        let model = LogViewModel(defaults: defaults)
        model.adbPath = nil
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return model
    }
}
