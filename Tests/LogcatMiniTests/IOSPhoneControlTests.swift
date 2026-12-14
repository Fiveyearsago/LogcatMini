import XCTest
import AppKit
import LogcatCore
@testable import LogcatMini

@MainActor final class IOSPhoneControlTests: XCTestCase {
    func testPhysicalPhonePreviewRequiresExplicitControlAndValidTeam() {
        let preview = IOSPreviewController()
        preview.connect(IOSDevice(udid: "unconnected", name: "QA", kind: .usb))
        XCTAssertFalse(preview.controllable)
        XCTAssertFalse(preview.preparingControl)
        preview.enablePhoneControl(team: "")
        XCTAssertNotNil(preview.controlError)
        XCTAssertFalse(preview.sendText("未启用"))
        preview.stop()
        XCTAssertNil(preview.controlError)
        XCTAssertNil(preview.target)
    }

    func testUSBPhoneReceivesMouseGesturesAndComposedText() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let udid = env["LOGCAT_MINI_PHONE_QA"], let team = env["LOGCAT_MINI_PHONE_TEAM"] else {
            throw XCTSkip("Requires an explicitly selected USB iPhone and signing team")
        }
        let device = IOSDevice(udid: udid, name: "USB QA", kind: .usb)
        let bundle = "com.logcatmini.qa.controlprobe"
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/IOSBuildProbe/Probe.xcodeproj")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await IOSDeviceService.xcrun(["xcodebuild", "-quiet", "-project", fixture.path, "-scheme", "Probe",
            "-destination", "id=" + udid, "-derivedDataPath", directory.path, "DEVELOPMENT_TEAM=" + team,
            "CODE_SIGNING_ALLOWED=YES", "PRODUCT_BUNDLE_IDENTIFIER=" + bundle, "build"], timeout: 120)
        _ = try await IOSDeviceService.xcrun(["devicectl", "device", "install", "app", "--device", udid,
            directory.appendingPathComponent("Build/Products/Debug-iphoneos/Probe.app").path, "--quiet"])
        let preview = IOSPreviewController()
        defer { preview.stop() }
        preview.connect(device)
        preview.enablePhoneControl(team: team)
        let deadline = Date().addingTimeInterval(200)
        while !preview.liveFrames && preview.controlError == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(150))
        }
        guard preview.controllable, preview.liveFrames else {
            return XCTFail(preview.controlError ?? "Timed out waiting for the first interactive phone frame")
        }
        _ = try await IOSDeviceService.xcrun(["devicectl", "device", "process", "launch", "--device", udid,
            "--terminate-existing", "--quiet", bundle])

        func receipt(_ matches: ([String: Any]) -> Bool) async throws -> [String: Any] {
            let path = directory.appendingPathComponent("control.json")
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(250))
                try? FileManager.default.removeItem(at: path)
                _ = try? await IOSDeviceService.xcrun(["devicectl", "device", "copy", "from", "--device", udid,
                    "--domain-type", "appDataContainer", "--domain-identifier", bundle, "--source", "Documents/control.json",
                    "--destination", path.path, "--quiet"])
                if let data = try? Data(contentsOf: path), let state = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                   matches(state) { return state }
                if let error = preview.controlError { throw LocalBuildError.message(error) }
            }
            throw LocalBuildError.message("Timed out waiting for the fixture to record the input.")
        }

        let state = try await receipt { $0["ready"] as? Bool == true }
        let size = NSSize(width: try XCTUnwrap(state["width"] as? Double), height: try XCTUnwrap(state["height"] as? Double))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        let surface = IOSMirrorSurfaceView(frame: NSRect(origin: .zero, size: size))
        window.contentView = surface
        surface.preview = preview; surface.enabled = true; surface.image = preview.image
        func mouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: size.height - y),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            switch type {
            case .leftMouseDown: surface.mouseDown(with: event)
            case .leftMouseDragged: surface.mouseDragged(with: event)
            default: surface.mouseUp(with: event)
            }
        }
        func tap(_ x: CGFloat, _ y: CGFloat) throws {
            try mouse(.leftMouseDown, x: x, y: y); try mouse(.leftMouseUp, x: x, y: y)
        }
        try await Task.sleep(for: .milliseconds(500))
        try tap(150, 150)
        _ = try await receipt { $0["taps"] as? Int == 1 }
        try tap(150, 240)
        _ = try await receipt { $0["editing"] as? Bool == true }
        let sample = "Mac 中文 +_=! 🙂"
        surface.insertText(sample, replacementRange: NSRange(location: NSNotFound, length: 0))
        _ = try await receipt { $0["text"] as? String == sample }
        surface.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        _ = try await receipt { $0["text"] as? String == String(sample.dropLast()) }
        try tap(150, 150)
        _ = try await receipt { $0["taps"] as? Int == 2 }
        try mouse(.leftMouseDown, x: 75, y: 380)
        try mouse(.leftMouseDragged, x: 150, y: 380)
        try mouse(.leftMouseUp, x: 225, y: 380)
        _ = try await receipt { $0["drags"] as? Int == 1 }
        preview.stop()
        XCTAssertFalse(preview.sendText("已断开"))
    }
}
