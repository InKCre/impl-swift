import CryptoKit
import Darwin
import Foundation
import PeerCore
import PostgresNIO

public struct OriginalArchive: Sendable, Identifiable {
    public let id: Int
    public let storage: Int
    public let metadata: Metadata

    public struct Metadata: Codable, Sendable {
        public let filename: String
        public let sha256: String
        public let bytes: Int
        public let archivedAt: Date

        enum CodingKeys: String, CodingKey {
            case filename, sha256, bytes
            case archivedAt = "archived_at"
        }
    }

    static let relationPrefix = "archive:v1:"
}

extension LocalFilesRepository {
    public func archiveStorageOptions() async throws -> [WebDAVBinaryStorage.Option] {
        try await database.withConnection(for: target, credentials: credentials) {
            try await WebDAVBinaryStorage.options(on: $0)
        }
    }

    public func archives(for record: FileRecord) async throws -> [OriginalArchive] {
        try await database.withConnection(for: target, credentials: credentials) {
            try await archives(for: record.id, on: $0)
        }
    }

    public func archiveOriginal(
        _ record: FileRecord, source: DirectorySource, directory: URL, storageID: Int
    ) async throws -> OriginalArchive {
        let candidates: [WebDAVBinaryStorage]
        do {
            candidates = try await database.withConnection(for: target, credentials: credentials) {
                connection in
                try await connection.withTransaction(logger: PeerDatabase.logger) { connection in
                    try await checkArchiveSource(record, source: source, on: connection)
                    return try await WebDAVBinaryStorage.resolveWriteTarget(
                        storageID, on: connection)
                }
            }
        } catch {
            if PeerDatabase.isCancellation(error) { throw CancellationError() }
            throw PeerDatabase.failure(error)
        }
        let candidateIDs = Set(candidates.map(\.id))
        guard let storage = candidates.randomElement(),
            let maximumBytes = candidates.map(\.maximumBytes).max()
        else {
            throw PeerError.needsAction("请选择有可写成员的存储池。")
        }
        let location = try PeerFileLocation(uri: record.metadata.location)
        let original = try location.localURL(for: target.peerID)
        let snapshot = try OriginalFileSnapshot(
            original: original, directory: directory, expectedPath: source.config.path,
            maximumBytes: maximumBytes)
        defer { snapshot.remove() }

        let metadata = snapshot.metadata
        if let existing = try await archives(for: record).first(where: {
            candidateIDs.contains($0.storage) && $0.metadata.sha256 == metadata.sha256
        }) {
            return existing
        }

        let relation = try OriginalArchive.relationPrefix + FileJSON.encode(metadata)
        let pointer = try await storage.put(file: snapshot.file)
        do {
            let (version, inserted) = try await database.withConnection(
                for: target, credentials: credentials
            ) { connection in
                try await connection.withTransaction(logger: PeerDatabase.logger) { connection in
                    try await checkArchiveSource(record, source: source, on: connection)
                    if let existing = try await archives(for: record.id, on: connection)
                        .first(where: {
                            candidateIDs.contains($0.storage)
                                && $0.metadata.sha256 == metadata.sha256
                        })
                    {
                        return (existing, false)
                    }

                    let rows = try await connection.query(
                        """
                        INSERT INTO inkcre.blocks(resolver,content,storage)
                        VALUES ('core.file.v1',\(pointer.uuidString.lowercased()),\(storage.id)) RETURNING id
                        """, logger: PeerDatabase.logger)
                    for try await id in rows.decode(Int.self) {
                        try await InfoBase.relate(
                            record.id, to: id, content: relation, on: connection)
                        return (
                            OriginalArchive(id: id, storage: storage.id, metadata: metadata), true
                        )
                    }
                    throw PeerError.connection("信息库未返回归档资料标识。")
                }
            }
            if !inserted { await storage.discard(pointer) }
            return version
        } catch {
            // A lost COMMIT response can leave a live graph reference to this object.
            if let transaction = error as? PostgresTransactionError,
                transaction.commitError == nil,
                transaction.beginError != nil
                    || (transaction.closureError != nil && transaction.rollbackError == nil)
            {
                await Task.detached { await storage.discard(pointer) }.value
            }
            throw PeerDatabase.failure(error, dispatched: true)
        }
    }

    public func saveArchive(
        _ version: OriginalArchive, for record: FileRecord, to destination: URL
    ) async throws {
        let (storage, pointer) = try await database.withConnection(
            for: target, credentials: credentials
        ) { connection -> (WebDAVBinaryStorage, UUID) in
            let rows = try await connection.query(
                """
                SELECT b.content FROM inkcre.relations r JOIN inkcre.blocks b ON b.id=r.to_
                WHERE r.from_=\(record.id) AND b.id=\(version.id) AND b.storage=\(version.storage)
                  AND b.resolver='core.file.v1' AND left(r.content,length(\(OriginalArchive.relationPrefix)))=\(OriginalArchive.relationPrefix)
                """, logger: PeerDatabase.logger)
            var pointer: UUID?
            for try await content in rows.decode(String.self) {
                pointer = UUID(uuidString: content)
            }
            guard let pointer else { throw PeerError.needsAction("归档版本已移除或存储指针有误。") }
            return (
                try await WebDAVBinaryStorage.resolve(version.storage, on: connection),
                pointer
            )
        }
        let downloaded = try await storage.download(pointer)
        defer { try? FileManager.default.removeItem(at: downloaded) }
        let handle = try FileHandle(forReadingFrom: downloaded)
        defer { try? handle.close() }
        let (bytes, digest) = try OriginalFileSnapshot.digest(
            handle, limit: version.metadata.bytes)
        guard bytes == version.metadata.bytes, digest == version.metadata.sha256 else {
            throw PeerError.needsAction("下载的字节与归档版本不一致。")
        }
        try Task.checkCancellation()
        let manager = FileManager.default
        if manager.fileExists(atPath: destination.path) {
            let directory = try manager.url(
                for: .itemReplacementDirectory, in: .userDomainMask,
                appropriateFor: destination, create: true)
            defer { try? manager.removeItem(at: directory) }
            let replacement = directory.appendingPathComponent("archive")
            try manager.moveItem(at: downloaded, to: replacement)
            _ = try manager.replaceItemAt(destination, withItemAt: replacement)
        } else {
            try manager.moveItem(at: downloaded, to: destination)
        }
    }

    private func archives(for id: Int, on connection: PostgresConnection) async throws
        -> [OriginalArchive]
    {
        let prefix = OriginalArchive.relationPrefix
        let rows = try await connection.query(
            """
            SELECT b.id,b.storage,substring(r.content from length(\(prefix))+1)
            FROM inkcre.relations r JOIN inkcre.blocks b ON b.id=r.to_
            WHERE r.from_=\(id) AND left(r.content,length(\(prefix)))=\(prefix)
              AND b.resolver='core.file.v1' AND b.storage IS NOT NULL
            ORDER BY b.id DESC
            """, logger: PeerDatabase.logger)
        var versions: [OriginalArchive] = []
        for try await (id, storage, content) in rows.decode((Int, Int, String).self) {
            let metadata = try FileJSON.decode(OriginalArchive.Metadata.self, content)
            guard metadata.bytes >= 0 else { throw PeerError.invalid("归档文件大小无效。") }
            versions.append(OriginalArchive(id: id, storage: storage, metadata: metadata))
        }
        return versions
    }

    private func checkArchiveSource(
        _ record: FileRecord, source: DirectorySource, on connection: PostgresConnection
    ) async throws {
        let current = try await locked(source.id, on: connection, requireEnabled: false)
        guard current.config.path == source.config.path, let block = current.block else {
            throw PeerError.needsAction("目录位置已改变，请重新选择文件。")
        }
        let rows = try await connection.query(
            """
            SELECT b.content FROM inkcre.relations r JOIN inkcre.blocks b ON b.id=r.to_
            WHERE r.from_=\(block) AND r.content='manages' AND b.id=\(record.id)
              AND b.resolver IN (\(LocalFilesContract.resolver),\(LocalFilesContract.legacyResolver))
            FOR UPDATE OF b
            """, logger: PeerDatabase.logger)
        for try await content in rows.decode(String.self) {
            let metadata = try FileJSON.decode(FileMetadata.self, content)
            if metadata.available && metadata.location == record.metadata.location { return }
        }
        throw PeerError.needsAction("原件位置已改变，请刷新文件列表。")
    }
}

private struct OriginalFileSnapshot {
    let file: URL
    let metadata: OriginalArchive.Metadata

    init(original: URL, directory: URL, expectedPath: String, maximumBytes: Int) throws {
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        let root = directory.resolvingSymlinksInPath()
        guard root.path == URL(fileURLWithPath: expectedPath).resolvingSymlinksInPath().path else {
            throw PeerError.needsAction("目录位置已改变，请重新选择目录。")
        }
        // Foundation and enumeration can disagree about the /private prefix of a macOS path.
        let resolved = root.withUnsafeFileSystemRepresentation { path -> String? in
            guard let path, let canonical = realpath(path, nil) else { return nil }
            defer { free(canonical) }
            return String(cString: canonical)
        }
        let path = original.path
        let prefixes = [root.path, resolved].compactMap { $0 }.map {
            $0.hasSuffix("/") ? $0 : $0 + "/"
        }
        guard let prefix = prefixes.first(where: { path.hasPrefix($0) }) else {
            throw PeerError.invalid("原件超出已选择的目录。")
        }
        let relative = path.dropFirst(prefix.count).split(separator: "/")
        guard !relative.isEmpty, !relative.contains("."), !relative.contains("..") else {
            throw PeerError.invalid("原件路径无效。")
        }

        var folder = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw PeerError.needsAction("无法读取原件目录。") }
        defer { Darwin.close(folder) }
        for component in relative.dropLast() {
            let next = Darwin.openat(
                folder, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw PeerError.needsAction("原件目录已移动或无法访问。") }
            Darwin.close(folder)
            folder = next
        }
        let name = String(relative[relative.index(before: relative.endIndex)])
        let descriptor = Darwin.openat(
            folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw PeerError.needsAction("原件已移动或无法访问。") }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG else {
            throw PeerError.invalid("只能归档普通文件。")
        }
        guard before.st_size <= maximumBytes else {
            throw PeerError.needsAction("文件超过所选存储的大小限制（\(maximumBytes) 字节）。")
        }

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = temp.appendingPathComponent("original")
        do {
            try Data().write(to: file)
            let output = try FileHandle(forWritingTo: file)
            defer { try? output.close() }
            let (bytes, sha256) = try Self.digest(input, limit: maximumBytes, copyTo: output)
            try output.close()
            var after = stat()
            guard fstat(descriptor, &after) == 0, bytes == before.st_size,
                before.st_size == after.st_size,
                before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
            else { throw PeerError.needsAction("原件在读取时发生了变化，请重试。") }
            self.file = file
            self.metadata = .init(filename: name, sha256: sha256, bytes: bytes, archivedAt: Date())
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    static func digest(_ input: FileHandle, limit: Int, copyTo output: FileHandle? = nil)
        throws -> (Int, String)
    {
        var hash = SHA256()
        var size = 0
        while let chunk = try input.read(upToCount: 1_024 * 1_024), !chunk.isEmpty {
            try Task.checkCancellation()
            guard chunk.count <= limit - size else {
                throw PeerError.needsAction("文件字节数超出了本次允许的大小。")
            }
            size += chunk.count
            hash.update(data: chunk)
            try output?.write(contentsOf: chunk)
        }
        return (size, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
}
