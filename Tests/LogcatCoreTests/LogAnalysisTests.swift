import XCTest
@testable import LogcatCore

final class LogAnalysisTests: XCTestCase {
    private func entry(_ id: UInt64, _ text: String, time: String = "10:00:00.000") -> LogEntry {
        LogParser.parse("2026-12-12 \(time) 201 201 E QA: \(text)", id: id)!
    }
    func testTraceAndClockBoundaries() {
        XCTAssertEqual(LogAnalysis.trace(entry(1, #"{"trace_id":"A-7","v":1}"#)), "A-7")
        XCTAssertEqual(LogAnalysis.trace(entry(2, "trace_id=A72 op=login")), "A72")
        XCTAssertNil(LogAnalysis.trace(entry(3, "trace_id=A7 trace_id=A72")))
        XCTAssertNil(LogAnalysis.trace(entry(4, "trace_id=A7<…>")))
        XCTAssertNil(LogAnalysis.trace(entry(5, "other_trace_id=13")))
        XCTAssertEqual(LogAnalysis.interval(entry(1, ""), entry(2, "", time: "10:00:00.211001")), "211 ms")
        XCTAssertNil(LogAnalysis.interval(entry(1, ""), entry(2, "", time: "09:59:59.999")))
    }
    func testJSONDiffPreservesDuplicatesTypesAndNumbers() throws {
        let a = #"{"value":2,"value":"x","big":12345678901234567891,"time":17,"xs":[true,null]}"#
        let b = #"{"xs":[true,false],"time":18,"value":2,"big":12345678901234567892,"value":2}"#
        let diff = try XCTUnwrap(LogJSONComparison.compare(a,b,ignoreTime:true))
        XCTAssertEqual(diff.count, 3)
        XCTAssertEqual(diff.first(where: { $0.path.contains("#2") })?.before, #""x""#)
        XCTAssertEqual(diff.first(where: { $0.path.contains("big") })?.after, "12345678901234567892")
        XCTAssertEqual(LogJSONComparison.compare(a,b,ignoreTime:false)?.count, 4)
        XCTAssertNil(LogJSONComparison.compare(a,"<…> " + b,ignoreTime:true))
    }
    func testStackGroupingAndLogicalErrorCounter() {
        let rows = ["FATAL EXCEPTION: main", "Process: Test", "java.lang.IllegalStateException: a", "    at android.os.Looper.loop(Looper.java:1)",
                    "    at com.app.UI.run(App.kt:1)", "java.lang.IllegalStateException: b", "    at com.app.UI.run(App.kt:1)", "network", "network"]
        let groups = LogAnalysis.groups(rows.enumerated().map { entry(UInt64($0.offset+1), $0.element) })
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].count, 2)
        XCTAssertEqual(groups[0].last.id, 6)
        var buffer = LogBuffer()
        buffer.append([entry(1,"part=1/2 data=ab"),entry(2,"part=2/2 data=cd")])
        XCTAssertEqual(buffer.errorIDs, [1])
        XCTAssertEqual(LogAnalysis.index(of: 2, in: buffer.entries), 0)
        var filter = LogFilter()
        filter.firstID = 2
        XCTAssertEqual(try filter.apply(to: buffer.entries).count, 1)
        buffer.setMergeRules([])
        XCTAssertEqual(buffer.errorIDs, [1])
        buffer.clear()
        XCTAssertEqual(buffer.rawBytes, 0); XCTAssertEqual(buffer.errorCount, 0)
    }
    func testMaskedFileAndOfflineRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".log")
        defer { try? FileManager.default.removeItem(at: url) }
        let secret = "SENSITIVE"
        let items = [#"{"nested":{"token":"SENSITIVE","code":0},"GAID":"SENSITIVE"}"#,
                     "Authorization: Bearer SENSITIVE", "Cookie: a=SENSITIVE; b=SENSITIVE",
                     "https://example.test/?s=SENSITIVE&x=123", #"{"payload":"{\"password\":\"SENSITIVE\"}"}"#,
                     "GET ?token%3DSENSITIVE", "device_id=SENSITIVE", "trace_id=1001"]
            .enumerated().map { entry(UInt64($0.offset+1), $0.element) }
        let plan = LogExport(entries: items, device: secret, package: "app")
        try plan.write(to: url)
        XCTAssertEqual(try SavedLogFile.read(url).entries.map(\.raw), items.map(\.raw))
        try LogExport(entries: items, device: secret, package: "app", redacted: true).write(to: url)
        let text = try String(contentsOf: url)
        XCTAssertFalse(text.contains(secret), text)
        XCTAssertTrue(text.contains("trace_id=1001"))
        XCTAssertTrue(text.contains("x=123"))
        XCTAssertTrue(text.contains(#""code":0"#))
        XCTAssertTrue(items.first!.message.contains(secret))
    }
    func testImportIOSAndPlainLines() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".log")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = "plain\nNov  3 10:11:12.123456 Runner[123] <Error>: hello\r\n    at App.foo\n2026-12-12 10:00:00.123+0800 123 — I App: done"
        try text.write(to: url, atomically: true, encoding: .utf8)
        let file = try SavedLogFile.read(url)
        XCTAssertEqual(file.entries.map(\.message), ["plain","hello","    at App.foo","done"])
        XCTAssertEqual(file.errorCount, 2)
    }
    func testCancelLeavesOldDestinationIntact() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".log")
        defer { try? FileManager.default.removeItem(at: url) }
        try "existing".write(to: url, atomically: true, encoding: .utf8)
        let plan = LogExport(entries: Array(repeating: entry(1, "event"), count: 300_000), device: "phone", package: "app")
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            try plan.write(to: url)
        }
        do { try await task.value; XCTFail() } catch is CancellationError {}
        XCTAssertEqual(try String(contentsOf: url), "existing")
    }
}
