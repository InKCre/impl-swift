import AppKit
import Combine
import LocalFiles
import PeerCore

@MainActor
public final class LocalFilesModel: ObservableObject {
    @Published public private(set) var sources: [DirectorySource] = []
    @Published public private(set) var records: [FileRecord] = []
    @Published public var selectedSource: Int? {
        didSet {
            if oldValue != selectedSource {
                selectedFile = nil
                records = []
                loadRecords()
            }
        }
    }
    @Published public var selectedFile: Int? {
        didSet { if oldValue != selectedFile { loadContent() } }
    }
    @Published public private(set) var selectedContent: String?
    @Published public private(set) var contentIssue: String?
    @Published public private(set) var loadingContent = false
    @Published public private(set) var target: ConnectionTarget?
    @Published public private(set) var issue: String?
    @Published public private(set) var loading = false
    @Published public private(set) var working = false
    @Published public private(set) var running = false
    @Published public var removal: DirectorySource?
    @Published private var statuses: [String: String] = [:]
    @Published private var scanning: Set<String> = []
    public var editConnection: (() -> Void)?

    private let context: PeerHostContext
    private var bindings: [DirectoryBinding] = []
    private var monitors: [String: Monitor] = [:]
    var startWatcher = DirectoryWatcher.init(path:changed:)
    private var prepared: Set<UUID> = []
    private var timer: Task<Void, Never>?
    private var recordsTask: Task<Void, Never>?
    private var contentTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var directoryPanel: NSOpenPanel?

    private final class Monitor {
        let source: DirectorySource
        let target: ConnectionTarget
        let root: URL
        let scoped: Bool
        var watcher: DirectoryWatcher?
        var task: Task<Void, Never>?
        var needsReconciliation = true
        var watchIssue: String?
        init(source: DirectorySource, target: ConnectionTarget, root: URL, scoped: Bool) {
            self.source = source
            self.target = target
            self.root = root
            self.scoped = scoped
        }
    }

    public init(context: PeerHostContext) { self.context = context }
    private var bindingURL: URL {
        context.directory.appendingPathComponent("extensions/inkcre-local-files/directories.json")
    }
    public var source: DirectorySource? { sources.first { $0.id == selectedSource } }
    public var file: FileRecord? { records.first { $0.id == selectedFile } }
    private func key(_ source: Int, _ target: ConnectionTarget) -> String {
        "\(target.peerID).\(source)"
    }
    public func isScanning(_ source: DirectorySource) -> Bool {
        target.map { scanning.contains(key(source.id, $0)) } ?? false
    }
    public func status(_ source: DirectorySource) -> String {
        if !source.config.enabled { return "已暂停" }
        guard running else { return "扩展已停用" }
        if let target {
            let id = key(source.id, target)
            if !scanning.contains(id), let issue = monitors[id]?.watchIssue {
                return "\(issue) \(statuses[id] ?? "仍可手动扫描。")"
            }
            if let status = statuses[id] { return status }
        }
        return source.state.issue
            ?? (source.state.errors > 0 ? "\(source.state.errors) 个文件需要处理" : "正在监视")
    }
    public func hasAccess(_ source: DirectorySource) -> Bool {
        guard let target else { return false }
        return bindings.contains { $0.source == source.id && $0.peerID == target.peerID }
    }

    public func start() throws {
        if FileManager.default.fileExists(atPath: bindingURL.path) {
            bindings = try JSONDecoder().decode(
                [DirectoryBinding].self, from: Data(contentsOf: bindingURL))
        }
        prepared.removeAll()
        running = true
        timer = Task {
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(30)) } catch { break }
            }
        }
    }

    public func stop() async {
        running = false
        directoryPanel?.cancel(nil)
        directoryPanel = nil
        actionTask?.cancel()
        refreshTask?.cancel()
        timer?.cancel()
        recordsTask?.cancel()
        contentTask?.cancel()
        for monitor in monitors.values { monitor.task?.cancel() }
        await actionTask?.value
        await refreshTask?.value
        await timer?.value
        timer = nil
        recordsTask?.cancel()
        await recordsTask?.value
        contentTask?.cancel()
        await contentTask?.value
        loadingContent = false
        for id in Array(monitors.keys) { await stopMonitor(id) }
    }

    public func connectionDidChange(_ connection: ConnectionTarget) async {
        directoryPanel?.cancel(nil)
        directoryPanel = nil
        removal = nil
        recordsTask?.cancel()
        contentTask?.cancel()
        target = connection
        selectedSource = nil
        selectedFile = nil
        selectedContent = nil
        contentIssue = nil
        sources = []
        records = []
        issue = nil
        refreshTask?.cancel()
        await refreshTask?.value
        await refresh()
    }

    public func refresh() async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        guard running else { return }
        let task = Task {
            defer { refreshTask = nil }
            await performRefresh()
        }
        refreshTask = task
        await task.value
    }

    private func performRefresh() async {
        guard running else { return }
        loading = sources.isEmpty
        defer { loading = false }
        let saved: ConnectionSettings.SavedConnections
        do {
            saved = try await context.connections.loadAll()
            let current = saved.current
            if let target, current?.hasSameDatabaseConnection(as: target) != true {
                recordsTask?.cancel()
                selectedSource = nil
                selectedFile = nil
                sources = []
                records = []
            }
            target = current
        } catch {
            issue = error.localizedDescription
            return
        }
        let targets = saved.connections.filter { connection in
            connection.id == target?.id
                || bindings.contains {
                    $0.connectionID == connection.id && $0.peerID == connection.peerID
                }
        }
        for binding in bindings
        where !targets.contains(where: {
            $0.id == binding.connectionID && $0.peerID == binding.peerID
        }) {
            await stopMonitor(binding.id)
            statuses[binding.id] = "原目标连接不可用，请恢复该信息库的连接。"
        }
        if target == nil {
            sources = []
            records = []
        }
        await withTaskGroup(of: Void.self) { group in
            for connection in targets {
                group.addTask { await self.refresh(connection) }
            }
        }
    }

    private func refresh(_ connection: ConnectionTarget) async {
        guard running, !Task.isCancelled else { return }
        defer { if target?.id == connection.id { loading = false } }
        do {
            let repository = try await repository(connection)
            try await prepare(repository)
            try await repository.checkParticipation()
            let found = try await repository.sources()
            guard running, !Task.isCancelled else { return }
            if target?.id == connection.id {
                let old = selectedSource
                sources = found
                selectedSource = found.contains(where: { $0.id == old }) ? old : found.first?.id
                issue = nil
                loadRecords()
            }
            for binding in bindings.filter({ $0.connectionID == connection.id }) {
                guard let source = found.first(where: { $0.id == binding.source }),
                    source.config.enabled
                else {
                    await stopMonitor(binding.id)
                    continue
                }
                if monitors[binding.id]?.source.config != source.config {
                    await stopMonitor(binding.id)
                }
                if monitors[binding.id] == nil {
                    do { try startMonitor(binding, source: source, target: connection) } catch {
                        statuses[binding.id] = error.localizedDescription
                        continue
                    }
                }
                guard let monitor = monitors[binding.id] else { continue }
                if monitor.watcher == nil {
                    do {
                        monitor.watcher = try startWatcher(monitor.root.path) { [weak self] in
                            self?.schedule(binding.id, filesChanged: true)
                        }
                        monitor.watchIssue = nil
                        // The first snapshot after attaching covers any gap in event delivery.
                        monitor.needsReconciliation = true
                    } catch {
                        monitor.watchIssue = error.localizedDescription
                    }
                }
                if monitor.task == nil {
                    if monitor.needsReconciliation {
                        schedule(binding.id)
                    } else if !(try await repository.pendingScans(source)).isEmpty {
                        schedule(binding.id)
                    }
                }
            }
            for source in found
            where !bindings.contains(where: { $0.id == key(source.id, connection) }) {
                statuses[key(source.id, connection)] = "需要选择目录以恢复访问"
            }
        } catch {
            guard running, !Task.isCancelled else { return }
            let message = PeerDatabase.failure(error).localizedDescription
            if target?.id == connection.id { issue = message }
            for binding in bindings.filter({ $0.connectionID == connection.id }) {
                await stopMonitor(binding.id)
                statuses[binding.id] = message
            }
        }
    }

    private func startMonitor(
        _ binding: DirectoryBinding, source: DirectorySource, target: ConnectionTarget
    ) throws {
        guard running, !Task.isCancelled else { throw CancellationError() }
        var stale = false
        let root = try URL(
            resolvingBookmarkData: binding.bookmark, options: [.withSecurityScope, .withoutUI],
            relativeTo: nil, bookmarkDataIsStale: &stale)
        guard
            root.resolvingSymlinksInPath().path
                == URL(fileURLWithPath: source.config.path).resolvingSymlinksInPath().path
        else { throw PeerError.needsAction("目录位置已改变，请重新选择目录。") }
        let scoped = root.startAccessingSecurityScopedResource()
        let monitor = Monitor(source: source, target: target, root: root, scoped: scoped)
        do {
            if stale, let index = bindings.firstIndex(where: { $0.id == binding.id }) {
                bindings[index].bookmark = try root.bookmarkData(
                    options: [.withSecurityScope], includingResourceValuesForKeys: nil,
                    relativeTo: nil)
                try saveBindings()
            }
            monitors[binding.id] = monitor
        } catch {
            if scoped { root.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    private func stopMonitor(_ id: String) async {
        guard let monitor = monitors.removeValue(forKey: id) else { return }
        monitor.watcher?.stop()
        monitor.task?.cancel()
        await monitor.task?.value
        if monitor.scoped { monitor.root.stopAccessingSecurityScopedResource() }
        scanning.remove(id)
    }

    private func schedule(_ id: String, filesChanged: Bool = false) {
        guard running, let monitor = monitors[id] else { return }
        if filesChanged { monitor.needsReconciliation = true }
        guard monitor.task == nil else { return }
        scanning.insert(id)
        monitor.task = Task { [weak self, weak monitor] in
            guard let self, let monitor else { return }
            defer {
                monitor.task = nil
                scanning.remove(id)
            }
            while running, !Task.isCancelled {
                var job: SourceJob?
                var reconciling = false
                let repository: LocalFilesRepository
                do { repository = try await self.repository(monitor.target) } catch {
                    statuses[id] = error.localizedDescription
                    break
                }
                do {
                    let pending = try await repository.pendingScans(monitor.source)
                    for candidate in pending {
                        if let claimed = try await repository.claim(
                            candidate, source: monitor.source)
                        {
                            job = claimed
                            break
                        }
                    }
                    guard job != nil || monitor.needsReconciliation else { break }
                    reconciling = monitor.needsReconciliation
                    monitor.needsReconciliation = false
                    statuses[id] = "正在扫描…"
                    let state = try await DirectoryScanner.scan(
                        source: monitor.source, repository: repository, job: job
                    ) { [weak self] progress in
                        await self?.report(progress, id: id)
                    }
                    reconciling = false
                    if let job {
                        try await repository.close(
                            job, status: state.errors == 0 ? "finished" : "failed", state: state)
                    }
                    statuses[id] = state.errors == 0 ? nil : "\(state.errors) 个文件需要处理"
                    let updated = try await repository.sources()
                    if target?.peerID == monitor.source.config.peer, running, !Task.isCancelled {
                        sources = updated
                        loadRecords()
                    }
                } catch {
                    // A failed Job alone must not enqueue a second, untracked scan.
                    if reconciling { monitor.needsReconciliation = true }
                    let message =
                        PeerDatabase.isCancellation(error)
                        ? "扫描已停止" : PeerDatabase.failure(error).localizedDescription
                    statuses[id] = message
                    if !PeerDatabase.isCancellation(error), running {
                        do {
                            try await repository.reportIssue(message, source: monitor.source)
                        } catch {
                            statuses[id] = "\(message)；状态暂未写回信息库"
                        }
                    }
                    if let job, !Task.isCancelled, running {
                        let status =
                            Date() >= job.deadline
                            ? "timed_out"
                            : PeerDatabase.isCancellation(error) ? "aborted" : "failed"
                        do {
                            try await repository.close(
                                job, status: status, state: DirectoryState(issue: message))
                        } catch {
                            statuses[id] = "\(message)；任务终态待信息库核对"
                        }
                    }
                    break
                }
            }
        }
    }

    private func report(_ progress: ScanProgress, id: String) {
        statuses[id] = "\(progress.completed)/\(progress.total) · \(progress.filename)"
    }

    private func prepare(_ repository: LocalFilesRepository) async throws {
        guard !prepared.contains(repository.target.id) else { return }
        try await repository.prepare()
        prepared.insert(repository.target.id)
    }

    private func repository(_ target: ConnectionTarget) async throws -> LocalFilesRepository {
        let connection = try await context.connections.resolve(target)
        return LocalFilesRepository(
            target: connection, credentials: .keychain(context.credentials),
            database: context.database)
    }

    private func saveBindings() throws {
        try FileManager.default.createDirectory(
            at: bindingURL.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(bindings).write(to: bindingURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: bindingURL.path)
    }

    private func loadRecords() {
        recordsTask?.cancel()
        guard let source, let target else {
            records = []
            return
        }
        recordsTask = Task {
            do {
                let result = try await repository(target).records(source: source)
                guard !Task.isCancelled, selectedSource == source.id, self.target?.id == target.id
                else {
                    return
                }
                let previous = file
                records = result.sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
                if let selectedFile, !records.contains(where: { $0.id == selectedFile }) {
                    self.selectedFile = nil
                } else if previous?.bodyID != file?.bodyID
                    || previous?.bodyResolver != file?.bodyResolver
                    || previous?.metadata.revision != file?.metadata.revision || contentIssue != nil
                    || (file?.bodyID != nil && selectedContent == nil && !loadingContent)
                {
                    loadContent()
                }
            } catch {
                if !Task.isCancelled { issue = PeerDatabase.failure(error).localizedDescription }
            }
        }
    }

    public func loadContent() {
        contentTask?.cancel()
        selectedContent = nil
        contentIssue = nil
        loadingContent = false
        guard let file, file.bodyID != nil, let target else { return }
        loadingContent = true
        contentTask = Task {
            defer { if !Task.isCancelled { loadingContent = false } }
            do {
                let text = try await repository(target).content(for: file)
                guard !Task.isCancelled else { return }
                selectedContent = text
            } catch {
                if !Task.isCancelled {
                    contentIssue = PeerDatabase.failure(error).localizedDescription
                }
            }
        }
    }

    public func chooseDirectory(restoring source: DirectorySource? = nil) {
        guard !working, running else { return }
        guard let target else {
            editConnection?()
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = source == nil ? "监视目录" : "恢复访问"
        if let source { panel.directoryURL = URL(fileURLWithPath: source.config.path) }
        guard let window = NSApp.keyWindow else { return }
        directoryPanel = panel
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.directoryPanel = nil
            guard self.running, response == .OK, let url = panel.url else { return }
            Task { await self.addDirectory(url, target: target, restoring: source) }
        }
    }

    public func addDirectory(
        _ url: URL, target: ConnectionTarget, restoring source: DirectorySource? = nil
    ) async {
        guard running, !working else { return }
        working = true
        let task = Task { await addDirectoryImpl(url, target: target, restoring: source) }
        actionTask = task
        await task.value
        actionTask = nil
    }

    private func addDirectoryImpl(
        _ url: URL, target: ConnectionTarget, restoring source: DirectorySource?
    ) async {
        defer { working = false }
        let url = url.resolvingSymlinksInPath()
        do {
            if let source, source.config.path != url.path {
                throw PeerError.needsAction("请选择原目录：\(source.config.path)")
            }
            let bookmark = try url.bookmarkData(
                options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            let repository = try await repository(target)
            try await prepare(repository)
            guard running, !Task.isCancelled else { throw CancellationError() }
            let directory: DirectorySource
            if let source {
                directory = source
            } else {
                directory = try await repository.createDirectory(path: url.path)
            }
            let binding = DirectoryBinding(source: directory.id, target: target, bookmark: bookmark)
            bindings.removeAll { $0.id == binding.id }
            bindings.append(binding)
            try saveBindings()
            selectedSource = directory.id
            await refresh()
        } catch { issue = error.localizedDescription }
    }

    public func toggle(_ source: DirectorySource) {
        perform { target in
            let id = self.key(source.id, target)
            await self.stopMonitor(id)
            try await self.repository(target).setEnabled(!source.config.enabled, source: source)
        }
    }

    public func rescan(_ source: DirectorySource) {
        perform { target in
            _ = try await self.repository(target).submitScan(source)
            self.schedule(self.key(source.id, target))
        }
    }

    public func remove(_ source: DirectorySource) {
        removal = nil
        perform { target in
            let id = self.key(source.id, target)
            await self.stopMonitor(id)
            try await self.repository(target).remove(source)
            self.bindings.removeAll { $0.id == id }
            try self.saveBindings()
        }
    }

    private func perform(_ action: @escaping @MainActor (ConnectionTarget) async throws -> Void) {
        guard running, !working, let target else { return }
        working = true
        actionTask = Task {
            defer {
                working = false
                actionTask = nil
            }
            var failure: String?
            do {
                try Task.checkCancellation()
                try await action(target)
            } catch {
                failure =
                    PeerDatabase.isCancellation(error)
                    ? "目录状态已改变，请重新核对。" : PeerDatabase.failure(error).localizedDescription
            }
            await refresh()
            if let failure { issue = failure }
        }
    }

    func archiveRepository(for target: ConnectionTarget) async throws -> LocalFilesRepository {
        guard running, self.target?.id == target.id, self.target?.peerID == target.peerID else {
            throw CancellationError()
        }
        return try await repository(target)
    }

    func archiveDirectory(for source: DirectorySource, target: ConnectionTarget) throws -> URL {
        guard
            let binding = bindings.first(where: {
                $0.source == source.id && $0.peerID == target.peerID && $0.connectionID == target.id
            })
        else { throw PeerError.needsAction("请先为这个 Peer 恢复目录访问。") }
        var stale = false
        return try URL(
            resolvingBookmarkData: binding.bookmark, options: [.withSecurityScope, .withoutUI],
            relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    public func openOriginal(_ record: FileRecord, reveal: Bool = false) {
        do {
            guard let target else { return }
            let url = try PeerFileLocation(uri: record.metadata.location).localURL(
                for: target.peerID)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw PeerError.needsAction("原件已不在这个位置。")
            }
            if reveal {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else if !NSWorkspace.shared.open(url) {
                throw PeerError.needsAction("没有可打开此文件的应用。")
            }
        } catch { issue = error.localizedDescription }
    }
}
