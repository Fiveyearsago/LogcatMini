import AppKit
import SwiftUI
import XCTest
@testable import LogcatMini

final class QAConfigurationTests: XCTestCase {
    private let product = QAProduct(id: "demo", package: "qa.demo", name: "Demo UI")
    private func fixture(_ root: URL, appToken: String = "synthetic-adjust", firebasePackage: String = "qa.demo") throws {
        func write(_ path: String, _ object: [String: Any]) throws {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object).write(to: file)
        }
        let fb = "app/src/demo/google-services.json"
        try write("products/demo/product.json", [
            "schemaVersion": 1, "productId": "demo", "credentialsFile": "credentials.local.json", "firebaseFile": fb,
            "identity": ["applicationId": "qa.demo", "appName": "Demo Build", "versionName": "1.2.3", "versionCode": 123],
            "ui": ["displayName": "Demo UI", "template": "copy", "largeHeap": true],
            "attribution": ["milestones": [3, 5, 8].map { ["count": $0, "eventName": "synthetic_event_\($0)"] }],
            "ads": ["placements": ["maxRewarded": "synthetic-placement"]]])
        try write("products/demo/credentials.local.json", ["adjustAppToken": appToken, "admobApplicationId": "",
              "milestoneTokens": ["3": "synthetic-ua", "8": "synthetic-eight"], "notSupported": "synthetic-other"])
        try write(fb, ["project_info": ["project_id": "synthetic-project"], "client": [
            ["client_info": ["android_client_info": ["package_name": "wrong.brand"], "mobilesdk_app_id": "wrong-id"]],
            ["client_info": ["android_client_info": ["package_name": firebasePackage], "mobilesdk_app_id": "matching-id"],
             "api_key": [["current_key": "synthetic-firebase"]]]]])
    }

    func testLocalInputsAndFullFingerprintComparisonsNeverExportClientKeys() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try fixture(root)
        XCTAssertEqual(QAProduct.load(root), [product])
        let data = try XCTUnwrap(QAConfiguration.read(root: root, product: product, environment: [:]))
        func item(_ name: String) throws -> QAConfiguration.Entry { try XCTUnwrap(data.entries.first { $0.label == name }) }
        XCTAssertEqual(data.displayName, "Demo UI")
        XCTAssertEqual(try item("构建名称").value, "Demo Build")
        XCTAssertEqual(try item("应用 ID").value, "matching-id")
        XCTAssertEqual(try item("MAX 激励视频").value, "synthetic-placement")
        XCTAssertEqual(try item("展示 3 次 · 事件").value, "synthetic_event_3")
        XCTAssertTrue(try item("展示 3 次 · UA Token").matches("synthetic-ua"))
        XCTAssertTrue(try item("Adjust App Token").matches("synthetic-adjust"))
        XCTAssertFalse(try item("Adjust App Token").matches("synthetic-adjust "))
        XCTAssertNotNil(try item("展示 5 次 · UA Token").issue)
        XCTAssertTrue(try item("AdMob Application ID").issue?.contains("待补") == true)
        XCTAssertNil(try item("MAX 开屏（预留）").issue)
        XCTAssertTrue(try item("API Key").matches("synthetic-firebase"))
        let all = data.entries.map(\.summary).joined()
        for secret in ["synthetic-adjust", "synthetic-ua", "synthetic-other", "synthetic-firebase", "synthetic-eight"] {
            XCTAssertFalse(all.contains(secret))
        }
        XCTAssertEqual(Set(data.entries.map(\.id)).count, data.entries.count)
    }

    func testMissingFilesOverridesAndFirebaseMismatchNeverBorrowAnotherProductsValues() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try fixture(root, firebasePackage: "another.package")
        let env = ["PRODUCT_DEMO_CREDENTIALS_FILE": "override.json"]
        let data = try XCTUnwrap(QAConfiguration.read(root: root, product: product, environment: env))
        XCTAssertTrue(data.usesOverride)
        XCTAssertNotNil(data.entries.first { $0.label == "Android 客户端" }?.issue)
        XCTAssertFalse(data.entries.contains { $0.value == "matching-id" || $0.value == "wrong-id" })
        XCTAssertFalse(data.entries.contains { $0.matches("synthetic-adjust") })
        try Data(#"{"adjustAppToken":"another-adjust"}"#.utf8).write(to: root.appendingPathComponent("app/override.json"))
        let updated = try XCTUnwrap(QAConfiguration.read(root: root, product: product, environment: env))
        XCTAssertTrue(updated.entries.contains { $0.matches("another-adjust") })
        try FileManager.default.removeItem(at: root.appendingPathComponent("app/src/demo/google-services.json"))
        let missing = try XCTUnwrap(QAConfiguration.read(root: root, product: product, environment: [:]))
        XCTAssertNotNil(missing.entries.first { $0.label == "项目 ID" }?.issue)
        XCTAssertNil(QAConfiguration.read(root: root, product: QAProduct(id: "../demo", package: "qa.demo", name: "X")))
    }

    func testManualProgressIsScopedAndChangedValuesRequireReviewAgain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let other = root.appendingPathComponent("elsewhere")
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: root); prefs.removePersistentDomain(forName: suite) }
        try fixture(root)
        try fixture(other)
        let config = try XCTUnwrap(QAConfiguration.read(root: root, product: product, environment: [:]))
        config.save(Set(config.entries.map(\.reviewKey)), in: prefs)
        XCTAssertEqual(config.reviewed(in: prefs).count, config.entries.count)
        let outside = try XCTUnwrap(QAConfiguration.read(root: other, product: product, environment: [:]))
        XCTAssertTrue(outside.reviewed(in: prefs).isEmpty)
        try fixture(root, appToken: "changed")
        let changed = try XCTUnwrap(QAConfiguration.read(root: root, product: product, environment: [:]))
        XCTAssertEqual(changed.reviewed(in: prefs).count, changed.entries.count - 1)
        try fixture(root)
        let restored = try XCTUnwrap(QAConfiguration.read(root: root, product: product, environment: [:]))
        XCTAssertEqual(restored.reviewed(in: prefs).count, restored.entries.count - 1)
        XCTAssertFalse(String(describing: prefs.dictionaryRepresentation()).contains("synthetic-adjust"))
    }

    func testBuildInputWarningsFollowProductRules() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try fixture(root)
        let url = root.appendingPathComponent("products/demo/product.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["tool"] = ["type": "wifi"]
        json["ui"] = ["template": "chargeJoy"]
        json["services"] = ["simulatedAdDelayMs": -1]
        json["api"] = ["production": "http://api.example.org", "test": "http://api.example.org"]
        for invalid in [true, Int(Int32.max) + 1, 0, 1.25] as [Any] {
            json["identity"] = ["applicationId": product.package, "appName": "Demo", "versionCode": invalid]
            try JSONSerialization.data(withJSONObject: json).write(to: url)
            let config = try XCTUnwrap(QAConfiguration.read(root: root, product: product, environment: [:]))
            for label in ["版本号", "正式接口", "测试接口", "模拟广告延迟（毫秒）", "界面模板"] {
                XCTAssertNotNil(config.entries.first { $0.label == label }?.issue, label)
            }
        }
    }

    @MainActor func testConfiguredBrandsAndPanel() async throws {
        guard let path = ProcessInfo.processInfo.environment["LCQA_INTEGRATION_ROOT"] else {
            throw XCTSkip("Requires a local product checkout")
        }
        let root = URL(fileURLWithPath: path)
        let products = QAProduct.load(root)
        XCTAssertFalse(products.isEmpty)
        for brand in products {
            let config = try XCTUnwrap(QAConfiguration.read(root: root, product: brand, environment: [:]))
            XCTAssertEqual(config.packageID, brand.package)
            XCTAssertEqual(config.displayName, brand.name)
            XCTAssertEqual(config.sections.count, 7)
            XCTAssertEqual(config.entries.count, 52)
            XCTAssertTrue(config.entries.filter { ["版本号", "界面模板", "正式接口", "测试接口", "模拟广告延迟（毫秒）"].contains($0.label) }
                .allSatisfy { $0.issue == nil })
            XCTAssertEqual(config.entries.filter { $0.label.contains("UA Token") && $0.sensitive }.count, 3)
            XCTAssertTrue(config.entries.filter { $0.section == "Firebase" }.allSatisfy { $0.issue == nil })
            XCTAssertTrue(config.entries.filter { $0.issue != nil }.allSatisfy { $0.label == "AdMob Application ID" })
        }
        let model = QAWorkspace()
        model.configure(root, package: "com.charge.cash.rewards")
        model.choose(.configuration)
        XCTAssertFalse(model.deviceRequired)
        model.run(target: nil, build: nil)
        XCTAssertFalse(model.busy)
        for mode in [ColorScheme.light, .dark] {
            let view = QAWorkspaceView(qa: model, palette: AppTheme.system.palette(for: mode), target: nil, build: nil)
                .environment(\.colorScheme, mode)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 675),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: mode == .light ? .aqua : .darkAqua)
            window.contentView = host
            defer { window.contentView = nil }
            try await Task.sleep(nanoseconds: 360_000_000)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width, 840)
            if let dir = ProcessInfo.processInfo.environment["LCQA_CONFIG_PREVIEW_DIR"] {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
                    to: URL(fileURLWithPath: dir).appendingPathComponent(mode == .light ? "config-light.png" : "config-dark.png"))
            }
        }
    }
}
