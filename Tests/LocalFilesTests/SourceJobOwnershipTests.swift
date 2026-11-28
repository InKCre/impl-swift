import Foundation
import LocalFiles
import PeerCore
import Testing

@Suite(.enabled(if: ProcessInfo.processInfo.environment["INKCRE_FILES_TEST_DATABASE"] != nil))
struct SourceJobOwnershipTests {
    enum Completion: CaseIterable {
        case finished, cancelled, remoteAbort, expired

        var status: String {
            switch self {
            case .finished: "finished"
            case .cancelled, .remoteAbort: "aborted"
            case .expired: "timed_out"
            }
        }
    }

    @Test(arguments: Completion.allCases)
    func onlyTheExecutorClosesAfterTheScanExits(_ completion: Completion) async throws {
        let env = ProcessInfo.processInfo.environment
        let target = ConnectionTarget(
            host: "127.0.0.1", port: Int(env["INKCRE_FILES_TEST_PORT"] ?? "55483")!,
            database: try #require(env["INKCRE_FILES_TEST_DATABASE"]), username: "inkcre_core",
            tls: .disable)
        let observerTarget = ConnectionTarget(
            host: target.host, port: target.port, database: target.database,
            username: target.username, tls: target.tls)
        let password = try #require(env["INKCRE_FILES_TEST_PASSWORD"])
        let owner = PeerDatabase()
        let observer = PeerDatabase()
        let repository = LocalFilesRepository(target: target, password: password, database: owner)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("Synthetic file".utf8).write(to: directory.appendingPathComponent("note.txt"))
        try await repository.prepare()
        let source = try await repository.createDirectory(path: directory.path)
        let jobID = try await repository.submitScan(source)
        let pool = try await observer.client(for: observerTarget, password: password)
        if completion == .expired {
            try await pool.query("UPDATE inkcre.jobs SET timeout_seconds=5 WHERE id=\(jobID)")
        }

        let (entered, enteredSignal) = AsyncStream<Void>.makeStream()
        let (cancelled, cancelledSignal) = AsyncStream<Void>.makeStream()
        let (released, releaseSignal) = AsyncStream<Void>.makeStream()
        let pending = try await repository.pendingScans(source)
        let execution = Task {
            try await DirectoryScanner.run(
                source: source, repository: repository, pendingJobs: pending
            ) {
                _ in
                await withTaskCancellationHandler {
                    enteredSignal.yield()
                    // Model a file operation that must finish even after cancellation is delivered.
                    await Task {
                        for await _ in released { break }
                    }.value
                } onCancel: {
                    cancelledSignal.yield()
                }
            }
        }
        defer {
            releaseSignal.finish()
            execution.cancel()
        }
        try await waitForSignal(entered)
        switch completion {
        case .finished: break
        case .cancelled:
            execution.cancel()
            try await waitForSignal(cancelled)
        case .remoteAbort:
            try await pool.query("UPDATE inkcre.jobs SET abort_requested=true WHERE id=\(jobID)")
        case .expired:
            try await waitForSignal(cancelled)
        }

        // Discovery uses a distinct database session while the owner is blocked in the scan.
        let pendingAbort = try await repository.submitScan(source)
        try await pool.query("UPDATE inkcre.jobs SET abort_requested=true WHERE id=\(pendingAbort)")
        let found = try await observer.withConnection(for: observerTarget, password: password) {
            connection in
            try await SourceJobs.pending(source: source.id, on: connection)
        }
        #expect(found.isEmpty)
        let active = try await pool.query(
            "SELECT status::text,closed_at IS NULL FROM inkcre.jobs WHERE id=\(jobID)"
        )
        .decode((String, Bool).self).first { _ in true }
        #expect(active?.0 == "running" && active?.1 == true)
        let pendingStatus = try await pool.query(
            "SELECT status::text FROM inkcre.jobs WHERE id=\(pendingAbort)"
        )
        .decode(String.self).first { _ in true }
        #expect(pendingStatus == "aborted")

        releaseSignal.finish()
        switch completion {
        case .finished:
            #expect(try await execution.value.errors == 0)
        case .cancelled, .remoteAbort:
            await #expect(throws: CancellationError.self) { try await execution.value }
        case .expired:
            await #expect(throws: PeerError.self) { try await execution.value }
        }
        let terminal = try await pool.query(
            "SELECT status::text,closed_at IS NOT NULL FROM inkcre.jobs WHERE id=\(jobID)"
        )
        .decode((String, Bool).self).first { _ in true }
        #expect(terminal?.0 == completion.status && terminal?.1 == true)

        await owner.shutdown()
        await observer.shutdown()
    }

    private func waitForSignal(_ signal: AsyncStream<Void>) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in signal { return }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                throw PeerError.needsAction("等待扫描的测试信号超时。")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }
}
