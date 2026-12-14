import AppKit
import Combine
import LogcatCore

final class LogInbox {
    enum Format { case android, iosDevice, iosSimulator }
    private let lock = NSLock()
    private var session = UUID()
    private var nextID: UInt64 = 0
    private var pending: [LogEntry] = []
    private var consumed = 0
    private var previous: LogEntry?
    private var dropped = 0
    var backlog: Int { lock.lock(); defer { lock.unlock() }; return pending.count - consumed }
    var nextRecordID: UInt64 { lock.lock(); defer { lock.unlock() }; return nextID + 1 }
    func reset(_ id: UUID) { lock.lock(); defer { lock.unlock() }; session = id; pending.removeAll(); consumed = 0; previous = nil; dropped = 0 }
    func receive(_ lines: [String], session id: UUID, format: Format = .android) {
        lock.lock(); defer { lock.unlock() }
        guard session == id else { return }
        let received = Date()
        for line in lines {
            if line.hasPrefix("---------") || line.isEmpty { continue }
            if format == .iosDevice && (line.hasPrefix("[connected:") || line.hasPrefix("[disconnected:")) {
                previous = nil; continue
            }
            nextID += 1
            let parsed: LogEntry?
            switch format {
            case .android: parsed = LogParser.parse(line, id: nextID)
            case .iosDevice: parsed = IOSLogParser.device(line, id: nextID)
            case .iosSimulator: parsed = IOSLogParser.simulator(line, id: nextID)
            }
            if var parsed { parsed.receivedAt = received; pending.append(parsed); previous = parsed }
            else if format != .iosSimulator, let p = previous {
                var row = LogEntry(id: nextID, date: p.date, time: p.time, pid: p.pid, tid: p.tid, level: p.level, tag: p.tag, message: line, raw: line)
                row.receivedAt = received; pending.append(row)
            }
        }
    }
    func drain(limit: Int? = nil) -> ([LogEntry], Int) {
        lock.lock(); defer { lock.unlock() }
        let end = min(pending.count, consumed + (limit ?? (pending.count - consumed)))
        let result = (Array(pending[consumed..<end]), dropped); consumed = end; dropped = 0
        if consumed == pending.count { pending.removeAll(keepingCapacity: true); consumed = 0 }
        else if consumed >= 4096 && consumed >= pending.count / 2 { pending.removeFirst(consumed); consumed = 0 }
        return result
    }
}

@MainActor final class LogViewModel: ObservableObject {
    @Published var toolsSheet: LogSheet?
    @Published private(set) var sessionID = UUID()
    @Published private(set) var scope = LogScope()
    @Published private(set) var inspection: LogInspection?
    @Published var jump: LogJump?
    @Published var selectionInterval: String?
    @Published var analyzing = false
    @Published private(set) var exportProgress: Double?
    @Published private(set) var backlog = 0
    @Published private(set) var aliases: [String: String] = [:]
    @Published private(set) var installations: [InstallMark] = []
    @Published private(set) var dismissedMark: UUID?
    var newMark: InstallMark? {
        guard let last = installations.first, last.id != dismissedMark, last.serial == selectedSerial,
              last.user == sessionKey.user, last.package == nil || selectedPackage.isEmpty || last.package == selectedPackage else { return nil }
        return last
    }
    func dismissMark() { dismissedMark = installations.first?.id }
    @Published private(set) var uidCheck: Date?
    @Published private(set) var uidChange: Date?
    private var analysisTask: Task<Void, Never>?
    private var analysisID = UUID()
    private var exporter: Task<Void, Error>?
    private var exportID = UUID()
    private var visibleErrorIDs: [UInt64] = []
    private var batchLimit = 1_000
    var openArchive: ((URL) -> Void)?
    var isFile = false
    var isIOS = false
    var captureInbox: LogInbox { inbox }
    weak var logTable: CopyTableView?
    var displayed: [LogEntry] { inspection?.rows ?? visible }
    var displayKey: String { tableFilterKey + (inspection?.id.uuidString ?? "") }
    var referenceRow: LogEntry? { inspection?.reference ?? scope.reference }
    var sourceRows: [LogEntry] { paused ? pausedSnapshot : buffer.entries }
    enum FindPane { case list, detail }
    let listFind = LogFindState()
    let detailFind = LogFindState()
    let media = DeviceMediaController()
    let mirror: DeviceMirrorController
    let builds: LocalBuildController
    var localBuildTarget: LocalBuildController.Target? {
        guard let path = adbPath, let device, device.ready else { return nil }
        return .init(adb: path, serial: device.id, name: device.name)
    }
    @Published var mirrorShown = false
    private var projectMirrorOwner: UUID?
    func connectMirror() { mirror.connect(path: adbPath, device: device) }
    func toggleMirror() {
        if mirrorShown { closeMirror() } else {
            mirrorShown = true
            if projectMirrorOwner == nil || (!mirror.isStreaming && mirror.state != .connecting) { connectMirror() }
        }
    }
    func closeMirror() {
        mirrorShown = false
        if projectMirrorOwner == nil { mirror.stop() }
    }

    func showProjectMirror(_ owner: UUID, target: ProjectTarget) {
        guard let device, device.ready, device.id == target.serial, selectedPackage == target.packageID,
              package?.uid == String(target.uid) else { return }
        projectMirrorOwner = owner
        if mirror.serial != target.serial || (!mirror.isStreaming && mirror.state != .connecting) { connectMirror() }
    }

    func hideProjectMirror(_ owner: UUID) {
        guard projectMirrorOwner == owner else { return }
        projectMirrorOwner = nil
        if !mirrorShown { mirror.stop() }
    }
    private func releaseProjectMirror() {
        if let owner = projectMirrorOwner { hideProjectMirror(owner) }
    }
    var activeFindPane = FindPane.list
    private var findSubscription: AnyCancellable?
    private let defaults: UserDefaults
    let mergeSettings: LogMergeSettings
    @Published private(set) var rebuildingMergeRules = false
    @Published private(set) var mergeRevision = 0
    private var mergeSubscription: AnyCancellable?
    private var mergeTask: Task<Void, Never>?
    private var mergeWorker: Task<(LogBuffer, [LogEntry]), Never>?
    private var mergeGeneration = UUID()
    private var mergePending: [LogEntry] = []
    init(defaults: UserDefaults = .standard, mergeSettings: LogMergeSettings? = nil) {
        self.defaults = defaults
        aliases = defaults.dictionary(forKey: "devices.alias") as? [String:String] ?? [:]
        self.mergeSettings = mergeSettings ?? .shared
        buffer = LogBuffer(mergeRules: self.mergeSettings.rules)
        mirror = DeviceMirrorController(defaults: defaults)
        builds = LocalBuildController(defaults: defaults)
        filterHistory = FilterHistory(defaults: defaults)
        selectedSerial = defaults.string(forKey: "selectedSerial") ?? ""
        selectedPackage = defaults.string(forKey: "selectedPackage") ?? ""
        adbPath = ADB.locate(custom: defaults.string(forKey: "adbPath"))
        favorites = PackageFavorites(defaults: defaults)
        includeSystem = defaults.bool(forKey: "apps.includeSystem")
        builds.onInstallMark = { [weak self] target, package, info in
            self?.recordInstall(device: target.serial, package: package, info: info)
        }
        mirror.installer.onInstallMark = { [weak self] serial, name in
            self?.recordInstall(device: serial, package: nil, info: name)
        }
        mirror.installer.onInstalled = { [weak self] serial in
            Task { @MainActor [weak self] in
                guard let self, self.selectedSerial == serial else { return }
                await self.refreshPackages()
            }
        }
        builds.onSaved = { [weak self] package in self?.selectPackage(package) }
        builds.onInstalled = { [weak self] target, package in
            guard let self, self.selectedSerial == target.serial else { return }
            await self.refreshPackages()
            guard self.selectedSerial == target.serial else { return }
            self.selectPackage(package)
            if !self.running { self.start() }
        }
        mirror.installer.installationAllowed = { [weak self] in self?.builds.busy != true }
        builds.installationAllowed = { [weak self] in self?.mirror.installer.isInstalling != true }
        findSubscription = listFind.$query.dropFirst().debounce(for: .milliseconds(120), scheduler: RunLoop.main).sink { [weak self] _ in
            self?.rebuildListFind()
        }
        mergeSubscription = self.mergeSettings.$rules.dropFirst().sink { [weak self] rules in
            self?.rebuildMergeRules(rules)
        }
    }
    /// Rebuild off the main thread; keep incoming records and the frozen viewport intact.
    func rebuildMergeRules(_ rules: [LogMergeRule]) {
        mergeTask?.cancel(); mergeWorker?.cancel(); mergeGeneration = UUID()
        let generation = mergeGeneration, snapshot = buffer, frozen = pausedSnapshot
        mergePending = []; rebuildingMergeRules = true
        let worker = Task.detached(priority: .userInitiated) {
            var rebuilt = snapshot; rebuilt.setMergeRules(rules, shouldCancel: { Task.isCancelled })
            var pausedBuffer = LogBuffer()
            if !Task.isCancelled { pausedBuffer.append(frozen); pausedBuffer.setMergeRules(rules, shouldCancel: { Task.isCancelled }) }
            return (rebuilt, pausedBuffer.entries)
        }
        mergeWorker = worker
        mergeTask = Task { [weak self] in
            let result = await worker.value
            guard let self, !Task.isCancelled, self.mergeGeneration == generation else { return }
            self.buffer = result.0; self.buffer.append(self.mergePending); self.mergePending = []
            if self.paused { self.pausedSnapshot = result.1 }
            self.rebuildingMergeRules = false; self.mergeTask = nil; self.mergeWorker = nil
            self.errorCount = self.buffer.errorCount; self.totalCount = self.buffer.entries.count; self.evicted = self.buffer.evicted + self.pendingLoss
            self.mergeRevision += 1; self.applyFilters()
        }
    }
    private func cancelMergeRebuild() {
        mergeGeneration = UUID(); mergeTask?.cancel(); mergeTask = nil; mergeWorker?.cancel(); mergeWorker = nil
        mergePending = []; rebuildingMergeRules = false
    }
    var currentFind: LogFindState { inspectorFullscreen || (activeFindPane == .detail && selectedLog != nil) ? detailFind : listFind }
    func openFind(_ pane: FindPane? = nil) {
        if let pane { activeFindPane = pane }
        if currentFind === listFind { follow = false }
        currentFind.open()
    }
    func toggleFind() {
        if currentFind.shown { currentFind.close() } else { openFind() }
    }
    func closeFind() -> Bool {
        guard currentFind.shown else { return false }
        currentFind.close(); return true
    }
    private func rebuildListFind() {
        listFind.rebuildLogMatches(in: displayed)
    }
    @Published var devices: [AndroidDevice] = []
    @Published var selectedSerial = "" {
        willSet { if newValue != selectedSerial { releaseProjectMirror() } }
        didSet { mirror.updateTarget(path: adbPath, device: device) }
    }
    @Published var packages: [AndroidPackage] = []
    @Published var selectedPackage = "" {
        willSet { if newValue != selectedPackage { releaseProjectMirror() } }
    }
    @Published var appSearch = ""
    @Published var logFullscreen = false
    @Published var inspectorFullscreen = false
    @Published var detailFormatted = false
    @Published var canFormatDetail = false
    func toggleDetailFormatting() {
        guard selectedLog != nil, canFormatDetail else { return }
        detailFormatted.toggle(); activeFindPane = .detail
    }
    func takeScreenshot(copy: Bool = false) {
        guard let path = adbPath, let device, device.ready else { return }
        if copy { media.copyScreenshot(path: path, device: device) }
        else { media.screenshot(path: path, device: device) }
    }
    func toggleRecording() {
        if media.saving { return }
        if media.recording { media.stopRecording() }
        else if media.canRetry { media.retrySave() }
        else if let path = adbPath, let device, device.ready { media.startRecording(path: path, device: device) }
    }
    @Published private(set) var favorites = PackageFavorites()
    @Published private(set) var favoriteMetadata: [String: AppMetadata] = [:]
    @Published private(set) var favoriteIcons: [String: NSImage] = [:]
    @Published private(set) var loadingFavoriteMetadata = false
    @Published private(set) var favoriteMetadataNotice: String?
    @Published var includeSystem = false { didSet { defaults.set(includeSystem, forKey: "apps.includeSystem") } }
    @Published var loadingApps = false
    @Published var minimum = LogLevel.verbose { didSet { applyFilters() } }
    @Published private(set) var filterHistory: FilterHistory
    private var lastRememberedFilter: SavedLogFilter?
    var currentFilter: SavedLogFilter { SavedLogFilter(query: query, tag: tag, regex: regex, minimum: minimum.rank) }
    func rememberFilter() {
        let current = currentFilter
        guard current.canSave, current != lastRememberedFilter else { return }
        filterHistory.remember(current); lastRememberedFilter = current
    }
    func toggleFilterFavorite() { filterHistory.toggleFavorite(currentFilter) }
    func clearFilterHistory() { filterHistory.clearRecent(); lastRememberedFilter = currentFilter }
    func restoreFilter(_ saved: SavedLogFilter) {
        rememberFilter()
        query = saved.query; tag = saved.tag; regex = saved.regex
        minimum = LogLevel.allCases[saved.minimum]
        rememberFilter()
    }
    @Published var query = "" { didSet { scheduleFilter() } }
    @Published var tag = "" { didSet { scheduleFilter() } }
    @Published var regex = false { didSet { applyFilters() } }
    @Published var filterError: String?
    @Published private(set) var filtering = false
    @Published var errorMessage: String?
    @Published var visible: [LogEntry] = []
    @Published var revision = 0
    @Published var selectedLog: LogEntry? {
        didSet {
            if selectedLog?.id != oldValue?.id || selectedLog?.mergedParts != oldValue?.mergedParts || selectedLog?.message != oldValue?.message {
                detailFormatted = false; canFormatDetail = false
            }
            if selectedLog == nil { inspectorFullscreen = false; activeFindPane = .list; detailFind.close() }
        }
    }
    @Published var running = false
    @Published private(set) var completedCaptureCount = 0
    @Published var follow = true
    @Published var paused = false
    @Published var totalCount = 0
    @Published var evicted = 0
    @Published var errorCount = 0
    @Published var receivedWhilePaused = 0
    @Published var adbPath: String? {
        willSet { if newValue != adbPath { releaseProjectMirror() } }
        didSet { mirror.updateTarget(path: adbPath, device: device) }
    }
    @Published var notice = ""
    private var buffer = LogBuffer()
    private var androidUsers: [String: UInt64] = [:]
    private struct SessionKey: Hashable {
        var user: UInt64
        var serial: String
        var package: String
    }
    private struct AppSession {
        var sessionID: UUID
        var scope: LogScope
        var buffer: LogBuffer
        var errors: Int
        var pendingLoss: Int
        var filter: SavedLogFilter
        var selectedLog: LogEntry?
        var follow: Bool
    }
    private var appSessions: [SessionKey: AppSession] = [:]
    private var devicePackages: [String: String] = [:]
    private var sessionKey: SessionKey { SessionKey(user: androidUsers[selectedSerial] ?? 0, serial: selectedSerial, package: selectedPackage) }
    private var restoringSession = false
    private var appliedFilter: SavedLogFilter?
    var tableFilterKey: String {
        let filter = appliedFilter ?? currentFilter
        return "\(selectedSerial)\u{0}\(selectedPackage)\u{0}\(filter.minimum)\u{0}\(filter.query)\u{0}\(filter.tag)\u{0}\(filter.regex)\u{0}\(mergeRevision)\u{0}\(scope.id)\u{0}\(sessionID)"
    }
    private var capturedUID: String?
    private let stream = LogStream()
    private let inbox = LogInbox()
    private var generation = UUID()
    private var packageRequest = UUID()
    private var timer: Timer?
    private var pollTimer: Timer?
    private var filterTask: Task<Void, Never>?
    private var filterResultTask: Task<Void, Never>?
    private var filterWorker: Task<([LogEntry], [UInt64]), Error>?
    private var filterGeneration = UUID()
    private var filteringWith: SavedLogFilter?
    private var filterPendingFrom: Int?
    private var refreshing = false
    private var began = false
    private var pendingLoss = 0
    private var pausedSnapshot: [LogEntry] = []
    private var metadataTask: Task<Void, Never>?
    private var metadataRequest = UUID()
    private var metadataSerial = ""
    private let metadataService: AppMetadataService? = {
        let resources = Bundle.main.url(forResource: "LogcatMini_LogcatMini", withExtension: "bundle")
            .flatMap { Bundle(url: $0) } ?? Bundle.module
        guard let helper = resources.url(forResource: "AppMetadata", withExtension: "jar") else { return nil }
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logcat Mini/AppMetadata", isDirectory: true)
        return AppMetadataService(helperURL: helper, cacheDirectory: directory)
    }()

    var device: AndroidDevice? {
        guard let d = devices.first(where: { $0.id == selectedSerial }) else { return nil }
        return AndroidDevice(id: d.id, name: alias(d.id, original: d.name), state: d.state)
    }
    var package: AndroidPackage? { packages.first { $0.id == selectedPackage } }
    var selectedPackageUnavailable: Bool { !selectedPackage.isEmpty && !loadingApps && device?.ready == true && package == nil }
    var matchingApps: [AndroidPackage] {
        let matches = packages.filter { !favorites.contains($0.id) && builds.project(for: $0.id) == nil && (appSearch.isEmpty || $0.id.localizedCaseInsensitiveContains(appSearch)) }
        guard let current = matches.first(where: { $0.id == selectedPackage }) else { return matches }
        return [current] + matches.filter { $0.id != current.id }
    }
    var matchingFavoriteIDs: [String] {
        favorites.packageIDs.filter {
            appSearch.isEmpty || $0.localizedCaseInsensitiveContains(appSearch) ||
            favoriteMetadata[$0]?.label.localizedCaseInsensitiveContains(appSearch) == true
        }
    }
    var matchingLocalProjects: [LocalBuildProject] {
        builds.projects.filter {
            !favorites.contains($0.packageID) && (appSearch.isEmpty || $0.packageID.localizedCaseInsensitiveContains(appSearch) ||
                $0.root.lastPathComponent.localizedCaseInsensitiveContains(appSearch))
        }
    }
    func toggleFavorite(_ packageID: String) {
        favorites.toggle(packageID)
        if favorites.contains(packageID) { refreshFavoriteMetadata() }
    }
    func isPackageListed(_ packageID: String) -> Bool { packages.contains { $0.id == packageID } }
    var sessionTitle: String { selectedPackage.isEmpty ? "全部应用日志" : selectedPackage }
    func requestContext(for entry: LogEntry) -> [LogEntry] {
        let source = paused ? pausedSnapshot : buffer.entries
        guard let index = LogAnalysis.index(of: entry.id, in: source) else { return [entry] }
        return Array(source[max(0, index - 600)..<min(source.count, index + 601)])
    }
    func toggleLogFullscreen() { logFullscreen.toggle() }
    var canStart: Bool { adbPath != nil && device?.ready == true && !loadingApps && (selectedPackage.isEmpty || package != nil) }

    func begin() {
        guard !began else { return }; began = true
        refreshFavoriteMetadata(readDevice: false)
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let model = self else { return }; Task { @MainActor [weak model] in model?.flush() }
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            guard let model = self else { return }; Task { @MainActor [weak model] in await model?.refreshDevices() }
        }
        Task { await refreshDevices() }
    }
    func shutdown() {
        cancelAnalysis(); exporter?.cancel(); listFind.cancelLogSearch()
        cancelFilterWork()
        cancelMergeRebuild(); mirror.stop(); rememberFilter(); filterTask?.cancel(); metadataTask?.cancel(); stream.stop(); timer?.invalidate(); pollTimer?.invalidate() }

    private func refreshFavoriteMetadata(readDevice: Bool = true) {
        metadataTask?.cancel()
        let request = UUID(), serial = selectedSerial
        metadataRequest = request; favoriteMetadataNotice = nil
        if metadataSerial != serial {
            metadataSerial = serial; favoriteMetadata = [:]; favoriteIcons = [:]
        }
        let ids = favorites.packageIDs.filter { isPackageListed($0) }
        let path = readDevice && device?.ready == true && !ids.isEmpty ? adbPath : nil
        loadingFavoriteMetadata = path != nil
        guard !serial.isEmpty, let service = metadataService else {
            loadingFavoriteMetadata = false; return
        }
        metadataTask = Task { [weak self] in
            let cached = await service.cached(serial: serial)
            guard let self, !Task.isCancelled, self.metadataRequest == request, self.selectedSerial == serial else { return }
            self.applyFavoriteMetadata(cached)
            guard let path else { return }
            do {
                let refreshed = try await service.refresh(adbPath: path, serial: serial, packageIDs: ids)
                guard !Task.isCancelled, self.metadataRequest == request, self.selectedSerial == serial else { return }
                self.applyFavoriteMetadata(refreshed)
                self.loadingFavoriteMetadata = false
            } catch {
                guard !Task.isCancelled, self.metadataRequest == request else { return }
                self.loadingFavoriteMetadata = false
                self.favoriteMetadataNotice = "名称和图标暂未更新，可点击设备旁的刷新按钮重试"
            }
        }
    }

    private func applyFavoriteMetadata(_ values: [String: AppMetadata]) {
        favoriteMetadata = values
        favoriteIcons = values.reduce(into: [:]) { icons, pair in
            if let data = pair.value.iconPNG, let image = NSImage(data: data) { icons[pair.key] = image }
        }
    }

    func refreshDevices() async {
        guard !refreshing, let path = adbPath else {
            if adbPath == nil { errorMessage = "未找到 ADB。请点击左下角选择 Android SDK 中的 adb。" }
            return
        }
        refreshing = true; defer { refreshing = false }
        do {
            let output = try await ADB.run(path: path, arguments: ["devices", "-l"])
            let updated = AndroidDevice.parse(output)
            let wasReady = device?.ready == true
            if devices != updated { devices = updated }
            mirror.updateTarget(path: adbPath, device: device)
            if selectedSerial.isEmpty, let first = updated.first(where: \.ready) {
                await selectDevice(first.id)
            } else if device?.ready == true && (!wasReady || packages.isEmpty && !loadingApps) {
                await refreshPackages()
            } else if device?.ready != true && running {
                stop(); errorMessage = device?.state == "unauthorized" ? "请在手机上允许 USB 调试，然后等待重新连接。" : "手机已断开连接，已保留当前日志。"
            } else if running && !loadingApps && !selectedPackage.isEmpty {
                await verifyCapturePackage(path: path)
            }
        } catch { errorMessage = error.localizedDescription }
    }

    /// Reinstalling an app can change its UID without changing the connected device.
    private func verifyCapturePackage(path: String) async {
        let serial = selectedSerial, id = selectedPackage, session = generation
        do {
            let output = try await ADB.run(path: path, arguments: ["-s", serial, "shell", "cmd", "package", "list", "packages", "--user", "current", "-U", id])
            guard generation == session, selectedSerial == serial, selectedPackage == id else { return }
            guard let updated = AndroidPackage.parse(output).first(where: { $0.id == id }) else {
                stop(); errorMessage = "当前应用已卸载或暂时不可用，已保留日志。安装完成后请刷新应用列表。"
                return
            }
            uidCheck = Date()
            if updated.uid != capturedUID {
                bindAndroidUser(updated.uid)
                uidChange = Date()
                if let index = packages.firstIndex(where: { $0.id == id }) { packages[index] = updated }
                else { packages.append(updated) }
                start()
            }
        } catch {
            // A transient metadata failure must not interrupt a healthy log stream.
        }
    }

    func selectDevice(_ serial: String) async {
        guard selectedSerial != serial || packages.isEmpty else { return }
        if selectedSerial != serial { activateDevice(serial) }
        refreshFavoriteMetadata(readDevice: false)
        defaults.set(serial, forKey: "selectedSerial")
        await refreshPackages()
    }

    private func saveSession() {
        rememberFilter()
        endInspection()
        appSessions[sessionKey] = AppSession(sessionID: sessionID, scope: scope, buffer: buffer, errors: errorCount, pendingLoss: pendingLoss,
                                           filter: currentFilter, selectedLog: selectedLog, follow: follow)
        devicePackages[selectedSerial] = selectedPackage
    }

    private func restoreSession() {
        cancelMergeRebuild()
        cancelFilterWork()
        resetTools()
        uidCheck = nil; uidChange = nil; capturedUID = nil
        let saved = appSessions.removeValue(forKey: sessionKey)
        sessionID = saved?.sessionID ?? UUID()
        scope = saved?.scope ?? LogScope()
        visibleErrorIDs = []
        filterTask?.cancel(); restoringSession = true
        buffer = saved?.buffer ?? LogBuffer(mergeRules: mergeSettings.rules); errorCount = saved?.errors ?? 0; pendingLoss = saved?.pendingLoss ?? 0
        let filter = saved?.filter ?? SavedLogFilter(query: "", tag: "", regex: false, minimum: 0)
        query = filter.query; tag = filter.tag; regex = filter.regex; minimum = LogLevel.allCases[filter.minimum]
        paused = false; pausedSnapshot = []; receivedWhilePaused = 0; follow = saved?.follow ?? true
        totalCount = buffer.entries.count; evicted = buffer.evicted + pendingLoss
        selectedLog = saved?.selectedLog; errorMessage = nil
        visible = []; appliedFilter = nil; filterError = nil; revision += 1
        listFind.close(); detailFind.close(); restoringSession = false; applyFilters()
        defaults.set(selectedPackage, forKey: "selectedPackage")
        if buffer.mergeRules != mergeSettings.rules { rebuildMergeRules(mergeSettings.rules) }
    }

    /// Sessions are scoped to both the device and the selected application (including all apps).
    func activateDevice(_ serial: String) {
        guard selectedSerial != serial else { return }
        stop(); saveSession()
        selectedSerial = serial; selectedPackage = devicePackages[serial] ?? ""
        packages = []; loadingApps = false; packageRequest = UUID()
        restoreSession()
    }

    // A different Android profile can run the same package under the same serial.
    // Reinstalls within one profile keep the existing session.
    func bindAndroidUser(_ uid: String) {
        guard !isFile, !isIOS, let raw = UInt64(uid) else { return }
        let user = raw / 100_000
        guard sessionKey.user != user else { androidUsers[selectedSerial] = user; return }
        stop(); saveSession()
        androidUsers[selectedSerial] = user
        restoreSession()
    }

    func refreshPackages() async {
        guard let path = adbPath, device?.ready == true else { return }
        let serial = selectedSerial, request = UUID(); packageRequest = request; loadingApps = true
        // An unscoped multi-user query returns comma-separated UIDs for the same package.
        // Match the phone's foreground user so each app has one valid logcat UID.
        var args = ["-s", serial, "shell", "cmd", "package", "list", "packages", "--user", "current", "-U"]
        if !includeSystem { args.append("-3") }
        do {
            let output = try await ADB.run(path: path, arguments: args)
            guard selectedSerial == serial, packageRequest == request, device?.ready == true else { return }
            packages = AndroidPackage.parse(output); loadingApps = false
            if let uid = package?.uid ?? packages.first?.uid {
                let previous = capturedUID
                bindAndroidUser(uid); uidCheck = Date()
                if let previous, previous != package?.uid { uidChange = uidCheck }
            }
            if !selectedPackage.isEmpty && !packages.contains(where: { $0.id == selectedPackage }) {
                stop(); errorMessage = "当前应用未在设备应用列表中找到，已保留日志。请检查安装状态或开启「显示系统应用」后刷新。"
            } else if !running || capturedUID != package?.uid {
                start()
            }
            refreshFavoriteMetadata()
        } catch {
            guard selectedSerial == serial, packageRequest == request else { return }
            loadingApps = false; errorMessage = error.localizedDescription
        }
    }

    func selectPackage(_ id: String, startCapture: Bool = true) {
        guard selectedPackage != id else { return }
        stop(); saveSession(); selectedPackage = id
        restoreSession(); if startCapture { start() }
    }

    func start() {
        guard canStart, let path = adbPath else { return }
        stop(); errorMessage = nil; generation = UUID(); let session = generation
        inbox.reset(session)
        do {
            try stream.start(path: path, serial: selectedSerial, uid: package?.uid, onLines: { [inbox] lines in
                inbox.receive(lines, session: session)
            }, onExit: { [weak self] reason in
                Task { @MainActor in
                    guard let self = self, self.generation == session else { return }
                    self.flush(limit: nil); self.running = false; self.errorMessage = reason
                }
            })
            capturedUID = package?.uid; running = true
        } catch { errorMessage = error.localizedDescription }
    }

    func toggleCapture() {
        if running {
            stop()
            completedCaptureCount += 1
        } else { start() }
    }
    func stop() { stream.stop(); flush(limit: nil); running = false; generation = UUID(); inbox.reset(generation) }
    func togglePause() {
        paused.toggle()
        endInspection()
        if paused { pausedSnapshot = buffer.entries }
        else { pausedSnapshot = []; receivedWhilePaused = 0; applyFilters() }
        if rebuildingMergeRules { rebuildMergeRules(mergeSettings.rules) }
    }
    var isFollowing: Bool { follow && !paused }
    func toggleFollow() {
        if inspection != nil { endInspection(); follow = true; return }
        if paused { togglePause(); follow = true }
        else { follow.toggle() }
    }
    func clear() {
        resetTools(); dismissMark(); sessionID = UUID(); visibleErrorIDs = []; backlog = 0
        cancelMergeRebuild(); cancelFilterWork(); buffer = LogBuffer(mergeRules: mergeSettings.rules)
        _ = inbox.drain(); buffer.clear(); visible = []; pausedSnapshot = []; selectedLog = nil
        totalCount = 0; errorCount = 0; evicted = 0; pendingLoss = 0; receivedWhilePaused = 0; revision += 1; rebuildListFind()
    }
    func flush(limit: Int? = 1_000) {
        let (batch, lost) = inbox.drain(limit: limit == nil ? nil : batchLimit)
        if !batch.isEmpty || lost > 0 {
            let start = ProcessInfo.processInfo.systemUptime
            ingest(batch, lost: lost)
            let cost = ProcessInfo.processInfo.systemUptime - start
            if cost > 0.018 { batchLimit = max(500, batchLimit / 2) }
            else if cost < 0.010 && inbox.backlog > 0 { batchLimit = min(2_000, batchLimit + 250) }
        }
        let waiting = inbox.backlog
        if backlog != waiting { backlog = waiting }
    }
    func ingest(_ batch: [LogEntry], lost: Int = 0) {
        if rebuildingMergeRules { mergePending.append(contentsOf: batch) }
        let changedFrom = buffer.append(batch)
        if let id = scope.firstID, scope.reference == nil,
           let first = buffer.entries.dropFirst(changedFrom).first(where: { ($0.sourceIDs.last ?? $0.id) >= id }) {
            scope.reference = first; scope.id = UUID()
        }
        pendingLoss += lost; totalCount = buffer.entries.count; evicted = buffer.evicted + pendingLoss
        errorCount = buffer.errorCount
        if paused { receivedWhilePaused += batch.count } else { applyFilters(changedFrom: changedFrom) }
    }
    private func scheduleFilter() {
        guard !restoringSession else { return }
        cancelFilterWork()
        filterTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, let self else { return }
            self.filterTask = nil; self.applyFilters()
        }
    }
    private func cancelFilterWork() {
        filterTask?.cancel(); filterTask = nil
        filterGeneration = UUID(); filterResultTask?.cancel(); filterResultTask = nil
        filterWorker?.cancel(); filterWorker = nil; filtering = false
        filteringWith = nil; filterPendingFrom = nil
    }
    private func applyFilters(changedFrom: Int? = nil) {
        guard !restoringSession else { return }
        if changedFrom == nil { endInspection(); selectionInterval = nil }
        // Incoming traffic must not bypass the typing debounce or restart a full-history worker.
        if let changedFrom {
            if filterTask != nil { return }
            if filtering, filteringWith == currentFilter, !paused {
                filterPendingFrom = min(filterPendingFrom ?? changedFrom, changedFrom)
                refreshSelectedLog(in: buffer.entries.dropFirst(changedFrom))
                return
            }
        }
        cancelFilterWork()
        do {
            let source = paused ? pausedSnapshot : buffer.entries
            let incremental = !paused && appliedFilter == currentFilter && filterError == nil && (changedFrom ?? 0) > 0
            let start = incremental ? min(changedFrom ?? 0, source.count) : 0
            let changed = source.dropFirst(start)
            refreshSelectedLog(in: changed)
            var filter = LogFilter(minimum: minimum, query: query, tag: scope.onlyTag == nil ? tag : "", regex: regex)
            filter.firstID = scope.firstID; filter.onlyTag = scope.onlyTag; filter.excludedTags = scope.excluded
            if changed.count > 2_000 {
                // An empty filter already shares the source array and needs no scan.
                if query.isEmpty, tag.isEmpty, minimum == .verbose, scope.empty {
                    appliedFilter = currentFilter; filterError = nil; visible = source; visibleErrorIDs = paused ? Self.errorIDs(source) : buffer.errorIDs
                    revision += 1; rebuildListFind()
                } else {
                    rebuildFiltersInBackground(source, filter: filter)
                }
                return
            }
            let matches = try filter.apply(to: Array(changed))
            appliedFilter = currentFilter; filterError = nil
            if incremental {
                guard let firstID = changed.first?.id else { return }
                var keep = visible.count
                while keep > 0 && visible[keep - 1].id >= firstID { keep -= 1 }
                guard keep != visible.count || !matches.isEmpty else { return }
                visible.removeLast(visible.count - keep); visible.append(contentsOf: matches)
                while let last = visibleErrorIDs.last, last >= firstID { visibleErrorIDs.removeLast() }
                visibleErrorIDs.append(contentsOf: Self.errorIDs(matches))
                if inspection == nil { listFind.replaceLogSuffix(from: firstID, entries: matches) }
            } else {
                visible = matches; visibleErrorIDs = Self.errorIDs(matches); rebuildListFind()
            }
            revision += 1
        } catch {
            visible = []; revision += 1; filterError = "正则表达式无效：" + error.localizedDescription
            visibleErrorIDs = []; if inspection == nil { listFind.rebuildLogMatches(in: []) }
        }
    }
    private func refreshSelectedLog(in entries: ArraySlice<LogEntry>) {
        guard inspection == nil, let selected = selectedLog else { return }
        var lower = entries.startIndex, upper = entries.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if entries[middle].id <= selected.id { lower = middle + 1 } else { upper = middle }
        }
        guard lower > entries.startIndex else { return }
        let refreshed = entries[lower - 1]
        guard refreshed.id == selected.id || refreshed.sourceIDs.contains(selected.id),
              refreshed != selected else { return }
        selectedLog = refreshed
    }
    private func rebuildFiltersInBackground(_ source: [LogEntry], filter: LogFilter) {
        let generation = filterGeneration, snapshotFilter = currentFilter
        filtering = true; filteringWith = snapshotFilter
        let worker = Task.detached(priority: .userInitiated) {
            let matches = try filter.apply(to: source, shouldCancel: { Task.isCancelled })
            return (matches, Self.errorIDs(matches))
        }
        filterWorker = worker
        filterResultTask = Task { [weak self] in
            do {
                let (matches, errors) = try await worker.value
                guard let self, !Task.isCancelled, self.filterGeneration == generation,
                      self.currentFilter == snapshotFilter else { return }
                let pendingFrom = self.filterPendingFrom
                self.filtering = false; self.filteringWith = nil
                self.filterWorker = nil; self.filterResultTask = nil; self.filterPendingFrom = nil
                self.appliedFilter = snapshotFilter; self.filterError = nil
                self.visible = matches; self.visibleErrorIDs = errors; self.revision += 1; self.rebuildListFind()
                if let pendingFrom { self.applyFilters(changedFrom: pendingFrom) }
            } catch {
                guard let self, !Task.isCancelled, self.filterGeneration == generation else { return }
                self.filtering = false; self.filteringWith = nil
                self.filterWorker = nil; self.filterResultTask = nil; self.filterPendingFrom = nil
                self.visible = []; self.revision += 1
                self.filterError = "正则表达式无效：" + error.localizedDescription
                self.visibleErrorIDs = []; if self.inspection == nil { self.listFind.rebuildLogMatches(in: []) }
            }
        }
    }
    @discardableResult func copyDetail(_ text: String) -> Bool {
        NSPasteboard.general.clearContents()
        let copied = NSPasteboard.general.setString(text, forType: .string)
        notice = copied ? "已复制日志详情" : "未能复制日志详情"
        return copied
    }
    func chooseADB() {
        let panel = NSOpenPanel(); panel.title = "选择 Android SDK 的 adb 可执行文件"
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk/platform-tools")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard FileManager.default.isExecutableFile(atPath: url.path) else { errorMessage = "请选择可执行的 adb 文件。"; return }
        stop(); adbPath = url.path; packages = []; defaults.set(url.path, forKey: "adbPath")
        refreshFavoriteMetadata(readDevice: false)
        errorMessage = nil; Task { await refreshDevices() }
    }
}

struct LogScope {
    var id = UUID()
    var firstID: UInt64?
    var reference: LogEntry?
    var onlyTag: String?
    var excluded = Set<String>()
    var empty: Bool { firstID == nil && onlyTag == nil && excluded.isEmpty }
}

struct LogJump {
    let token = UUID()
    let id: UInt64?
    var position: NSPoint?
}

struct LogInspection {
    let id = UUID()
    let title: String
    let rows: [LogEntry]
    let errorIDs: [UInt64]
    let reference: LogEntry?
    let anchor: LogEntry?
    let radius: Int
    let original: LogEntry?
    let position: NSPoint?
    let follow: Bool
}

struct InstallMark: Identifiable {
    let id = UUID()
    let serial: String
    let user: UInt64
    let package: String?
    let info: String
    let firstID: UInt64
    let date = Date()
}

struct CachedSession: Identifiable {
    let id: UUID
    let device: String
    let package: String
    let user: UInt64
    let count: Int
    let bytes: Int
}

extension LogViewModel {
    nonisolated private static func errorIDs(_ rows: [LogEntry]) -> [UInt64] {
        rows.compactMap { $0.level == .error || $0.level == .fatal ? $0.id : nil }
    }

    var diagnostics: String {
        let last = buffer.entries.last?.receivedAt?.formatted(date: .omitted, time: .standard) ?? "暂无"
        var status = [paused ? "暂停滚动" : running ? "采集中" : "已停止", "缓存 \(totalCount) 条", "最后接收 \(last)"]
        if !isIOS, let uid = package?.uid {
            status.append("UID \(uid)")
            if let uidCheck { status.append("核验 " + uidCheck.formatted(date: .omitted, time: .standard)) }
            if let uidChange { status.append("变更 " + uidChange.formatted(date: .omitted, time: .standard)) }
        }
        return status.joined(separator: " · ")
    }

    private func changeScope(_ update: (inout LogScope) -> Void) {
        endInspection()
        var next = scope
        update(&next)
        next.id = UUID()
        scope = next
        selectionInterval = nil
        applyFilters()
    }
    func mark(_ entry: LogEntry?) {
        let id = entry?.id ?? max(inbox.nextRecordID, (buffer.entries.last.map { $0.sourceIDs.last ?? $0.id } ?? 0) + 1)
        mark(id: id, reference: entry)
    }
    func mark(id: UInt64, reference: LogEntry? = nil) {
        dismissMark()
        let rows = sourceRows
        var lower = 0, upper = rows.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if (rows[mid].sourceIDs.last ?? rows[mid].id) < id { lower = mid + 1 } else { upper = mid }
        }
        let first = reference ?? (lower < rows.count ? rows[lower] : nil)
        changeScope { $0.firstID = id; $0.reference = first }
        if reference == nil { selectedLog = nil; follow = true }
        else { follow = false; selectedLog = reference; jump = LogJump(id: id) }
    }
    func unmark() { changeScope { $0.firstID = nil; $0.reference = nil } }
    func exclude(_ tag: String) {
        changeScope {
            if $0.onlyTag == tag { $0.onlyTag = nil }
            $0.excluded.insert(tag)
        }
        if selectedLog?.tag == tag { selectedLog = nil }
    }
    func only(_ tag: String?) {
        changeScope {
            $0.onlyTag = tag
            if let tag { $0.excluded.remove(tag) }
        }
    }
    func include(_ tag: String) { changeScope { $0.excluded.remove(tag) } }
    private func resetTools() {
        endInspection()
        toolsSheet = nil; selectionInterval = nil; jump = nil; scope = LogScope()
    }
    func cancelAnalysis() {
        analysisID = UUID(); analysisTask?.cancel(); analysisTask = nil
        if analyzing { analyzing = false }
    }
    @discardableResult func endInspection() -> Bool {
        cancelAnalysis()
        guard let current = inspection else { return false }
        inspection = nil; selectedLog = current.original; follow = current.follow; selectionInterval = nil
        jump = LogJump(id: current.original?.id, position: current.follow ? nil : current.position)
        rebuildListFind()
        return true
    }
    private func inspect(_ rows: [LogEntry], title: String, select: LogEntry?, anchor: LogEntry? = nil,
                         radius: Int = 0, reference: LogEntry? = nil, errors: [UInt64]? = nil) {
        cancelAnalysis()
        let previous = inspection
        let previousSelection = previous == nil ? selectedLog : previous?.original
        let previousPosition = previous == nil ? logTable?.enclosingScrollView?.contentView.bounds.origin : previous?.position
        inspection = LogInspection(title: title, rows: rows, errorIDs: errors ?? Self.errorIDs(rows),
                                   reference: reference, anchor: anchor, radius: radius, original: previousSelection,
                                   position: previousPosition, follow: previous?.follow ?? follow)
        selectionInterval = nil; follow = false; inspectorFullscreen = false; selectedLog = select
        jump = LogJump(id: select?.id ?? rows.first?.id)
        rebuildListFind()
    }
    /// Show an isolated snapshot, preserving the user's live filter and current selection.
    func showProjectLogs(taskCode: String?) {
        cancelAnalysis()
        let rows = sourceRows, token = analysisID, session = sessionID
        analyzing = true
        let worker = Task.detached(priority: .userInitiated) { () -> [LogEntry] in
            var result = [LogEntry]()
            for row in rows {
                if Task.isCancelled { return [] }
                if let taskCode {
                    if !taskCode.isEmpty && row.message.contains(taskCode) { result.append(row) }
                } else if row.tag == "ProjectCheck" { result.append(row) }
            }
            return result
        }
        analysisTask = Task { [weak self] in
            let matches = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard let self, self.analysisID == token, !Task.isCancelled else { return }
            self.analyzing = false
            guard self.sessionID == session else { return }
            guard let last = matches.last else {
                self.notice = "当前日志缓存中没有相关记录，请确认已开始采集。"
                return
            }
            self.inspect(matches, title: (taskCode.map { "包含 " + $0 } ?? "项目验证操作") + " · \(matches.count) 条", select: last)
        }
    }
    func showAll() {
        let rows = sourceRows
        inspect(rows, title: "未筛选快照", select: nil, errors: paused ? nil : buffer.errorIDs)
    }
    func showContext(_ entry: LogEntry, radius: Int = 20) {
        let source = sourceRows
        guard let index = LogAnalysis.index(of: entry.id, in: source) else { notice = "该条日志已不在当前缓存中"; return }
        let range = max(0, index - radius)..<min(source.count, index + radius + 1)
        let anchor = source[index]
        inspect(Array(source[range]), title: "前后文 · 前 \(index - range.lowerBound) / 后 \(range.upperBound - index - 1)",
                select: anchor, anchor: anchor, radius: radius)
    }
    func showTrace(_ entry: LogEntry) {
        guard let trace = LogAnalysis.trace(entry) else {
            errorMessage = "未找到唯一完整的 trace_id，请查看前后文。"; return
        }
        cancelAnalysis()
        let rows = sourceRows, start = scope.firstID ?? 0, token = analysisID
        analyzing = true
        let worker = Task.detached(priority: .userInitiated) { () -> [LogEntry] in
            var result: [LogEntry] = []
            for row in rows {
                if Task.isCancelled { return [] }
                guard (row.sourceIDs.last ?? row.id) >= start else { continue }
                if LogAnalysis.trace(row) == trace { result.append(row) }
            }
            return result
        }
        analysisTask = Task { [weak self] in
            let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard let self, self.analysisID == token, !Task.isCancelled else { return }
            self.analyzing = false
            guard let first = result.first, let index = LogAnalysis.index(of: entry.id, in: result) else {
                self.errorMessage = "这条日志不在本轮范围，请先显示此前日志。"; return
            }
            self.inspect(result, title: "trace_id = \(trace) · \(result.count) 条", select: result[index], reference: first)
        }
    }

    var matchingErrors: [UInt64] { inspection?.errorIDs ?? visibleErrorIDs }
    func moveError(_ direction: Int) {
        let ids = matchingErrors
        if ids.isEmpty {
            if let row = sourceRows.first(where: { $0.level == .error || $0.level == .fatal }) { showContext(row) }
            else { notice = "当前范围没有错误，暂停期间收到的日志需恢复后查看。" }
            return
        }
        let current = selectedLog?.id
        let target = direction > 0 ? ids.first(where: { $0 > (current ?? 0) }) ?? ids[0]
            : ids.last(where: { $0 < (current ?? UInt64.max) }) ?? ids[ids.count - 1]
        guard let index = LogAnalysis.index(of: target, in: displayed) else { return }
        follow = false; selectedLog = displayed[index]; jump = LogJump(id: target); selectionInterval = nil
    }

    var cachedSessions: [CachedSession] {
        func item(_ key: SessionKey, _ id: UUID, _ buffer: LogBuffer) -> CachedSession {
            CachedSession(id: id, device: key.serial, package: key.package, user: key.user, count: buffer.entries.count,
                          bytes: buffer.rawBytes + buffer.entries.count * MemoryLayout<LogEntry>.stride)
        }
        return [item(sessionKey, sessionID, buffer)] + appSessions.map { item($0.key, $0.value.sessionID, $0.value.buffer) }
            .sorted { $0.bytes > $1.bytes }
    }
    func snapshot(_ id: UUID) -> [LogEntry]? {
        if id == sessionID { return buffer.entries }
        return appSessions.values.first(where: { $0.sessionID == id })?.buffer.entries
    }
    func releaseCache(_ id: UUID) {
        if id == sessionID { clear(); return }
        if let key = appSessions.first(where: { $0.value.sessionID == id })?.key { appSessions.removeValue(forKey: key) }
    }
    func loadOffline(_ value: LogBuffer, name: String, select: UInt64? = nil) {
        clear()
        isFile = true; selectedSerial = "offline"; selectedPackage = name
        restoringSession = true; query = ""; tag = ""; minimum = .verbose; regex = false; restoringSession = false
        listFind.close(); follow = false; buffer = value; totalCount = value.entries.count
        errorCount = value.errorCount; applyFilters()
        if let select, let index = LogAnalysis.index(of: select, in: visible) {
            selectedLog = visible[index]; jump = LogJump(id: select)
        } else { jump = LogJump(id: visible.first?.id, position: .zero) }
    }

    var sessionMarks: [InstallMark] {
        installations.filter { $0.serial == selectedSerial && ($0.user == sessionKey.user) && ($0.package == nil || selectedPackage.isEmpty || $0.package == selectedPackage) }
    }
    func recordInstall(device: String, package: String?, info: String) {
        installations.insert(InstallMark(serial: device, user: androidUsers[device] ?? 0, package: package, info: info, firstID: inbox.nextRecordID), at: 0)
        if installations.count > 60 { installations.removeLast() }
    }
    func alias(_ serial: String, original: String) -> String {
        aliases[serial].map { "\($0) · \(original)" } ?? original
    }
    func setAlias(_ name: String, serial: String) {
        let value = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
        aliases[serial] = value.isEmpty ? nil : value
        defaults.set(aliases, forKey: "devices.alias")
        if serial == mirror.serial, let device { mirror.setDeviceName(device.name) }
    }
    func plan(_ rows: [LogEntry], masked: Bool = false) -> LogExport {
        LogExport(entries: rows, device: selectedSerial, package: selectedPackage, redacted: masked)
    }
    func export() { save(plan(visible)) }
    func save(_ snapshot: LogExport) {
        guard exportProgress == nil, !snapshot.entries.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "导出 \(snapshot.entries.count) 条\(snapshot.redacted ? "脱敏" : "")日志"
        panel.allowedContentTypes = [.plainText]
        let formatter = DateFormatter(); formatter.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "logcat-" + formatter.string(from: Date()) + ".log"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        write(snapshot, to: url)
    }
    func cancelExport() { exporter?.cancel() }
    func waitForExport() async { _ = try? await exporter?.value }
    func write(_ snapshot: LogExport, to url: URL) {
        guard exportProgress == nil else { return }
        exportProgress = 0
        let id = UUID(); exportID = id
        let worker = Task.detached(priority: .utility) { [weak self] in
            try snapshot.write(to: url) { [weak self] count in
                Task { @MainActor [weak self] in
                    guard let self, self.exportID == id, self.exportProgress != nil else { return }
                    self.exportProgress = Double(count) / Double(max(snapshot.entries.count, 1))
                }
            }
        }
        exporter = worker
        Task { [weak self] in
            let result = await worker.result
            guard let self, self.exportID == id else { return }
            self.exportProgress = nil; self.exporter = nil
            switch result {
            case .success: self.notice = "已导出 \(snapshot.entries.count) 条日志"
            case .failure(let error) where error is CancellationError: self.notice = "已取消导出"
            case .failure(let error): self.errorMessage = error.localizedDescription
            }
        }
    }
}
