import XCTest
import SwiftUI
import AppKit
import LogcatCore
@testable import LogcatMini

final class LogPerformanceTests: XCTestCase {
    private func entry(_ id: UInt64, _ message: String) -> LogEntry {
        LogEntry(id: id, date: "2026-12-08", time: "10:00:00.001", pid: "123", tid: "123",
                 level: .info, tag: "QA", message: message, raw: "2026-12-08 10:00:00.001 123 123 I QA: " + message)
    }
    private func history(_ count: Int = 300_000) -> [LogEntry] {
        (1...count).map { entry(UInt64($0), $0 % 1_000 == 0 ? "Adjust_Launch index=\($0)" : "event=background index=\($0)") }
    }
    @MainActor private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<2_000 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Background log work did not finish")
    }
    @MainActor private func model() -> LogViewModel {
        let name = "LogPerformanceTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        let model = LogViewModel(defaults: defaults)
        model.adbPath = nil
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return model
    }

    @MainActor func testThreeHundredThousandLogFindYieldsAndReconcilesIncomingMergedTail() async throws {
        let entries = history(), find = LogFindState()
        find.query = "adjust_launch"
        let start = CFAbsoluteTimeGetCurrent()
        find.rebuildLogMatches(in: entries)
        let dispatchMS = (CFAbsoluteTimeGetCurrent() - start) * 1_000
        XCTAssertTrue(find.searching)
        XCTAssertEqual(find.countLabel, "查找中…")
        // Both updates arrive before the main actor can commit the background snapshot.
        find.replaceLogSuffix(from: 300_000, entries: [entry(300_000, "no longer a hit"), entry(300_001, "Adjust_Launch part")])
        var merged = entry(300_001, "Adjust_Launch merged")
        merged.sourceIDs = [300_001, 300_002]
        find.replaceLogSuffix(from: 300_001, entries: [merged, entry(300_003, "ADJUST_LAUNCH latest")])
        try await waitUntil { !find.searching }
        XCTAssertEqual(find.matches, (1..<300).map { String($0 * 1_000) } + ["300001", "300003"])
        XCTAssertEqual(find.current, "1000")
        print("Performance: 300k find dispatch \(dispatchMS) ms; complete \((CFAbsoluteTimeGetCurrent() - start) * 1_000) ms")
    }

    @MainActor func testRapidQueryEditsAndCloseRejectOldFindResults() async throws {
        let entries = history(10_000), find = LogFindState()
        find.query = "background"; find.rebuildLogMatches(in: entries)
        find.query = "adjust_launch"; find.rebuildLogMatches(in: entries)
        XCTAssertNil(find.current)
        try await waitUntil { !find.searching }
        XCTAssertEqual(find.matches.count, 10)
        XCTAssertEqual(find.current, "1000")
        find.query = "background"; find.rebuildLogMatches(in: entries)
        find.close()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(find.searching); XCTAssertEqual(find.matches, []); XCTAssertNil(find.current)
    }

    @MainActor func testLargeFilterKeepsLiveTailAndRejectsResultsAfterClearOrSessionSwitch() async throws {
        let model = model(); defer { model.shutdown() }
        model.ingest(history())
        let oldKey = model.tableFilterKey
        model.query = "adjust_launch"; model.regex = false
        XCTAssertTrue(model.filtering)
        XCTAssertEqual(model.tableFilterKey, oldKey, "Typing must not invalidate the geometry of the previous result")
        model.ingest([entry(300_001, "adjust_launch received during filter")])
        try await waitUntil { !model.filtering }
        XCTAssertEqual(model.visible.count, 301)
        XCTAssertEqual(model.visible.last?.id, 300_001)
        XCTAssertNotEqual(model.tableFilterKey, oldKey)
        model.query = "["; model.regex = true
        try await waitUntil { !model.filtering }
        XCTAssertNotNil(model.filterError); XCTAssertTrue(model.visible.isEmpty)
        model.query = "adjust_launch"; model.regex = false
        model.clear()
        model.ingest([entry(400_000, "adjust_launch after clear")])
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(model.visible.map(\.id), [400_000])
        model.ingest(history(3_000).map { entry($0.id + 500_000, $0.message) })
        model.query = "background"; model.regex = false
        XCTAssertTrue(model.filtering)
        model.selectPackage("another-app", startCapture: false)
        model.ingest([entry(600_000, "new session")])
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(model.visible.map(\.message), ["new session"])
        XCTAssertEqual(model.query, "")
    }

    @MainActor func testFilterDebounceSurvivesIncomingLogsAndPauseUsesFrozenSnapshot() async throws {
        let model = model(); defer { model.shutdown() }
        model.ingest(history(5_000))
        let revision = model.revision
        model.query = "adjust_launch"
        model.ingest([entry(5_001, "adjust_launch before pause")])
        XCTAssertEqual(model.revision, revision, "Capture must not bypass the debounce")
        model.togglePause()
        model.ingest([entry(5_002, "adjust_launch after pause")])
        try await waitUntil { model.visible.count == 6 && !model.filtering }
        XCTAssertEqual(model.visible.last?.id, 5_001)
        model.togglePause()
        try await waitUntil { model.visible.count == 7 && !model.filtering }
        XCTAssertEqual(model.visible.last?.id, 5_002)
    }

    @MainActor func testWidthWorkerKeepsNewMessagesAndResetRejectsOldMeasurement() async throws {
        let table = CopyTableView()
        table.measureMessages(history(5_000)[...], fontSize: 15, reset: true)
        XCTAssertTrue(table.measuringMessages)
        let longer = entry(5_001, String(repeating: "long message 中文 ", count: 200))
        table.measureMessages([longer][...], fontSize: 15, reset: false)
        try await waitUntil { !table.measuringMessages }
        let expected = ceil(NSAttributedString(string: longer.displayMessage,
            attributes: [.font: NSFont.monospacedSystemFont(ofSize: 15, weight: .regular)]).size().width) + 4 + LogMessageCellView.trailingInset
        XCTAssertEqual(table.messageContentWidth, expected)
        table.measureMessages(history(5_000)[...], fontSize: 15, reset: true)
        table.measureMessages([entry(7_000, "short")][...], fontSize: 15, reset: true)
        let resetWidth = table.messageContentWidth
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(table.measuringMessages); XCTAssertEqual(table.messageContentWidth, resetWidth)
        XCTAssertLessThan(resetWidth, expected)
    }

    @MainActor func testSearchTypingAtThreeHundredThousandRowsDoesNotRemeasureOrMoveViewport() async throws {
        var entries = history()
        entries[150_000] = entry(150_001, String(repeating: "wide message ", count: 300))
        let find = LogFindState()
        let scroll = LogScrollView(frame: NSRect(x: 0, y: 0, width: 1_200, height: 500))
        let table = CopyTableView(frame: scroll.bounds)
        for (id, width) in [("level", 50.0), ("time", 150), ("tag", 230), ("message", 700)] {
            let column = NSTableColumn(identifier: .init(id))
            column.width = width; column.maxWidth = .greatestFiniteMagnitude
            table.addTableColumn(column)
        }
        scroll.documentView = table
        let view = LogTable(entries: entries, revision: 1, palette: AppTheme.nightfall.palette(for: .dark), fontSize: 15,
                            visibleColumns: [.level, .time, .tag, .message], filterKey: "session", follow: .constant(false),
                            selected: .constant(nil), find: find)
        let coordinator = view.makeCoordinator()
        coordinator.table = table; table.dataSource = coordinator; table.delegate = coordinator
        let initialStart = CFAbsoluteTimeGetCurrent()
        view.updateTable(scroll, coordinator: coordinator)
        let initialMS = (CFAbsoluteTimeGetCurrent() - initialStart) * 1_000
        XCTAssertTrue(table.measuringMessages)
        try await waitUntil { !table.measuringMessages }
        let width = table.messageContentWidth
        table.selectRowIndexes(IndexSet(integer: 123), byExtendingSelection: false)
        table.revealRowVertically(123); scroll.scrollHorizontally(by: 240)
        let viewport = scroll.contentView.bounds.origin
        let typingStart = CFAbsoluteTimeGetCurrent()
        for term in ["a", "ad", "adj", "adju", "adjust", "adjust_launch"] {
            find.query = term
            view.updateTable(scroll, coordinator: coordinator)
            XCTAssertFalse(table.measuringMessages)
            XCTAssertEqual(table.messageContentWidth, width)
            XCTAssertEqual(table.selectedRow, 123)
            XCTAssertEqual(scroll.contentView.bounds.origin, viewport)
        }
        XCTAssertEqual(coordinator.rowIndex(for: 300_000), 299_999)
        XCTAssertNil(coordinator.rowIndex(for: 300_001))
        var merged = entry(300_000, "merged"); merged.sourceIDs = [300_000, 300_001, 300_002]
        coordinator.rows = [entry(1, "first"), merged]
        XCTAssertEqual(coordinator.rowIndex(for: 300_001, includingMergedParts: true), 1)
        XCTAssertNil(coordinator.rowIndex(for: 300_001))
        print("Performance: 300k table first update \(initialMS) ms; six query edits \((CFAbsoluteTimeGetCurrent() - typingStart) * 1_000) ms")
    }

    @MainActor func testWorkspaceSwitchRetainsNativeViewAndCreatesOtherTabsLazily() async throws {
        let state = WorkspaceProbeState()
        let host = NSHostingView(rootView: WorkspaceProbeRoot(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try await waitUntil { state.created[0] == 1 }
        XCTAssertNil(state.created[1])
        for _ in 0..<3 {
            state.selected = 1
            try await waitUntil { state.active[0] == false && state.active[1] == true }
            state.selected = 0
            try await waitUntil { state.active[0] == true && state.active[1] == false }
        }
        XCTAssertEqual(state.created, [0: 1, 1: 1])
    }
}

@MainActor private final class WorkspaceProbeState: ObservableObject {
    @Published var selected = 0
    var created: [Int: Int] = [:]
    var active: [Int: Bool] = [:]
}

private struct WorkspaceProbeRoot: View {
    @ObservedObject var state: WorkspaceProbeState
    var body: some View {
        ZStack {
            RetainedWorkspace(active: state.selected == 0) { WorkspaceProbe(id: 0, state: state) }
            RetainedWorkspace(active: state.selected == 1) { WorkspaceProbe(id: 1, state: state) }
        }
    }
}

private struct WorkspaceProbe: NSViewRepresentable {
    let id: Int
    let state: WorkspaceProbeState
    @Environment(\.workspaceActive) private var active
    func makeNSView(context: Context) -> NSView {
        state.created[id, default: 0] += 1
        return NSView()
    }
    func updateNSView(_ view: NSView, context: Context) { state.active[id] = active }
}
