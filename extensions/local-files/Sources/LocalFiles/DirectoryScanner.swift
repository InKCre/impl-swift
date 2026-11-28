import Foundation
import PeerCore

public struct ScanProgress: Sendable {
    public let completed: Int
    public let total: Int
    public let filename: String
}

public enum DirectoryScanner {
    /// The caller must await the scan, including publication of any claimed Job's outcome.
    public static func run(
        source: DirectorySource, repository: LocalFilesRepository, pendingJobs: [Int],
        progress: @escaping @Sendable (ScanProgress) async -> Void = { _ in }
    ) async throws -> DirectoryState {
        for id in pendingJobs {
            try Task.checkCancellation()
            // Keep the claim receipt if cancellation races with the claim transaction's commit.
            let claimed = try await Task { try await repository.claim(id, source: source) }.value
            if let claimed {
                return try await run(
                    claimed, source: source, repository: repository, progress: progress)
            }
        }
        return try await scan(source: source, repository: repository, progress: progress)
    }

    private static func run(
        _ job: SourceJob, source: DirectorySource, repository: LocalFilesRepository,
        progress: @escaping @Sendable (ScanProgress) async -> Void
    ) async throws -> DirectoryState {
        let timeout = PeerError.needsAction("扫描已超时。")
        let (status, result): (SourceJob.TerminalStatus, Result<DirectoryState, any Error>) =
            await withThrowingTaskGroup(of: DirectoryState.self) { group in
                group.addTask {
                    let state = try await scan(
                        source: source, repository: repository, job: job, progress: progress)
                    try Task.checkCancellation()
                    if Date() >= job.deadline { throw timeout }
                    return state
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(job.deadline.timeIntervalSinceNow))
                    throw timeout
                }
                defer { group.cancelAll() }
                do {
                    let state = try await group.next()!
                    return (state.errors == 0 ? .finished : .failed, .success(state))
                } catch {
                    // Decide when stop is observed. Unwinding may itself outlast the budget.
                    if Date() >= job.deadline { return (.timedOut, .failure(timeout)) }
                    if PeerDatabase.isCancellation(error) { return (.aborted, .failure(error)) }
                    return (.failed, .failure(error))
                }
            }

        let state: DirectoryState
        switch result {
        case .success(let scanned):
            state = scanned
        case .failure(let error):
            state = DirectoryState(
                issue: status == .aborted
                    ? "扫描已停止" : PeerDatabase.failure(error).localizedDescription)
        }
        // The task group has drained the scan. Publish from a fresh task and database lease.
        do {
            try await Task { try await repository.close(job, status: status, state: state) }.value
        } catch {
            let message = state.issue.map { "\($0)；" } ?? ""
            throw PeerError.connection("\(message)任务 \(job.id) 终态待信息库核对。")
        }
        return try result.get()
    }

    public static func scan(
        source: DirectorySource, repository: LocalFilesRepository, job: SourceJob? = nil,
        progress: @escaping @Sendable (ScanProgress) async -> Void = { _ in }
    ) async throws -> DirectoryState {
        try Task.checkCancellation()
        let root = URL(fileURLWithPath: source.config.path, isDirectory: true)
        let identity: String
        let files: [URL]
        do {
            identity = try rootIdentity(root)
            files = try await background { try FileExtractor.files(in: root) }
        } catch is CancellationError { throw CancellationError() } catch {
            throw PeerError.needsAction("无法完整读取目录：\(error.localizedDescription)")
        }
        let records = try await repository.records(source: source)
        let paths = Set(files.map(\.path))
        let byPath = Dictionary(grouping: records, by: \.path)
        guard byPath.values.allSatisfy({ $0.count == 1 }) else {
            throw PeerError.invalid("目录中存在重复的文件资料位置。")
        }
        var used: Set<Int> = []
        var errors = 0
        var nextRemoteCheck = ContinuousClock.now
        func check(force: Bool = false) async throws {
            try Task.checkCancellation()
            guard let job else { return }
            if Date() >= job.deadline { throw PeerError.needsAction("扫描已超时。") }
            if force || ContinuousClock.now >= nextRemoteCheck {
                try await repository.check(job)
                nextRemoteCheck = .now.advanced(by: .seconds(5))
            }
        }
        for (index, url) in files.enumerated() {
            try await check()
            var record = byPath[url.path]?.first
            let previous = record?.metadata.revision
            let observation = try await background {
                try FileExtractor.observe(url, peer: source.config.peer, previous: previous)
            }
            if record == nil, let identity = observation.metadata.identity {
                let candidates = records.filter {
                    !paths.contains($0.path) && !used.contains($0.id)
                        && $0.metadata.identity == identity
                }
                if candidates.count == 1 { record = candidates[0] }
            }
            if let record { used.insert(record.id) }
            try await check()
            try await repository.save(observation, replacing: record, source: source)
            if observation.metadata.issue != nil { errors += 1 }
            await progress(
                ScanProgress(
                    completed: index + 1, total: files.count, filename: url.lastPathComponent))
        }
        try await check(force: true)
        guard try rootIdentity(root) == identity else {
            throw PeerError.needsAction("目录在扫描中变更，等待重新核对。")
        }
        let state = DirectoryState(scanned_at: Date(), errors: errors)
        try await repository.finishScan(
            source: source, missing: records.filter { !used.contains($0.id) }, state: state)
        return state
    }

    private static func rootIdentity(_ root: URL) throws -> String {
        let values = try URL(fileURLWithPath: root.path).resourceValues(forKeys: [
            .isDirectoryKey, .isSymbolicLinkKey, .volumeUUIDStringKey,
        ])
        guard values.isDirectory == true, values.isSymbolicLink != true,
            let volume = values.volumeUUIDString,
            let inode = try FileManager.default.attributesOfItem(atPath: root.path)[
                .systemFileNumber]
                as? NSNumber
        else { throw PeerError.needsAction("目录当前不可访问。") }
        return "\(volume):\(inode)"
    }

    private static func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T)
        async throws -> T
    {
        let task = Task.detached(priority: .utility, operation: work)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
