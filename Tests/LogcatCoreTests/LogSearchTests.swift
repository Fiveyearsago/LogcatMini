import XCTest
@testable import LogcatCore

final class LogSearchTests: XCTestCase {
    func testLogFindMatchesHighlightForUnicodeAndLiteralQueries() {
        let messages = ["🙂中文 ADJUST_LAUNCH", "Straße CAFÉ", "decomposed e\u{301}", "Kelvin",
                        "👨‍👩‍👧‍👦 emoji", "literal [a]|.*", ""]
        let entries = messages.enumerated().map {
            LogEntry(id: UInt64($0.offset), date: "", time: "", pid: "", tid: "", level: .info,
                     tag: "", message: $0.element, raw: $0.element)
        }
        for query in ["adjust_launch", "中文", "🙂", "straße", "STRASSE", "CAFÉ", "e\u{301}", "kelvin", "👩", "[a]|.*", "missing", ""] {
            let expected = entries.filter { !LogSearch.ranges(in: $0.fullText, query: query).isEmpty }.map { String($0.id) }
            XCTAssertEqual(LogSearch.matchingLogIDs(in: entries, query: query), expected, query)
        }
    }
    func testCancelledLogScanDoesNotReturnPartialMatches() {
        let entries = (1...1_000).map { LogEntry(id: UInt64($0), date: "", time: "", pid: "", tid: "",
                                               level: .info, tag: "", message: "TARGET", raw: "TARGET") }
        var checks = 0
        XCTAssertNil(LogSearch.matchingLogIDs(in: entries, query: "target", shouldCancel: {
            checks += 1
            return checks > 2
        }))
        XCTAssertEqual(LogSearch.matchingLogIDs(in: entries, query: "target")?.count, 1_000)
        checks = 0
        XCTAssertEqual(try LogFilter(query: "target").apply(to: entries, shouldCancel: {
            checks += 1
            return checks > 2
        }), [])
    }
    func testLiteralCaseInsensitiveMatchesUseUTF16Offsets() {
        let text = "🙂请求 OK|a / ok|A / 结束"
        let ranges = LogSearch.ranges(in: text, query: "ok|a")
        XCTAssertEqual(ranges, [NSRange(location: 5, length: 4), NSRange(location: 12, length: 4)])
        XCTAssertEqual(ranges.map { (text as NSString).substring(with: $0).lowercased() }, ["ok|a", "ok|a"])
        XCTAssertTrue(LogSearch.ranges(in: text, query: "").isEmpty)
        XCTAssertTrue(LogSearch.ranges(in: text, query: "unknown").isEmpty)
        XCTAssertEqual(LogSearch.ranges(in: "aaaa", query: "aa"), [NSRange(location: 0, length: 2), NSRange(location: 2, length: 2)])
    }
    func testFindsCollapsedJSONDescendantsAndTheirAncestorPath() throws {
        let document = try XCTUnwrap(LogJSONDocument.parse(#"result={"outer":{"items":[{"name":"TARGET🙂"},{"name":"Other"}]},"targetKey":false}"#))
        let hits = LogSearch.jsonHits(in: document, query: "target")
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(hits[0].ancestors.count, 4)
        XCTAssertEqual(hits[1].ancestors, [document.fragments[0].root.id])
        let collapsed = LogJSONTreeRow.visible(root: document.fragments[0].root, expanded: [])
        XCTAssertFalse(collapsed.contains { $0.node.id == hits[0].nodeID })
        let revealed = LogJSONTreeRow.visible(root: document.fragments[0].root, expanded: hits[0].ancestors)
        XCTAssertTrue(revealed.contains { $0.node.id == hits[0].nodeID })
    }
}
