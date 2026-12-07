import Foundation
import LocalFiles
import PeerCore
import PostgresNIO
import Testing

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["INKCRE_FILES_TEST_DATABASE"] != nil
            && ProcessInfo.processInfo.environment["INKCRE_FILES_TEST_WEBDAV_ENDPOINT"] != nil))
func readsExplicitArchiveVersionsAfterTheOriginalIsRemoved() async throws {
    let env = ProcessInfo.processInfo.environment
    let password = try #require(env["INKCRE_FILES_TEST_PASSWORD"])
    let target = ConnectionTarget(
        host: "127.0.0.1", port: try #require(Int(env["INKCRE_FILES_TEST_PORT"] ?? "55483")),
        database: try #require(env["INKCRE_FILES_TEST_DATABASE"]), username: "inkcre_core",
        tls: .disable)
    let database = PeerDatabase()
    let repository = LocalFilesRepository(target: target, password: password, database: database)
    let client = try await database.client(for: target, password: password)
    struct WebDAVConfig: Encodable {
        let endpoint: String
        let username: String
        let password: String
        let maxBytes = 80 * 1_024 * 1_024

        enum CodingKeys: String, CodingKey {
            case endpoint, username, password
            case maxBytes = "max_bytes"
        }
    }
    let webDAVConfig = try FileJSON.encode(
        WebDAVConfig(
            endpoint: #require(env["INKCRE_FILES_TEST_WEBDAV_ENDPOINT"]),
            username: #require(env["INKCRE_FILES_TEST_WEBDAV_USERNAME"]),
            password: #require(env["INKCRE_FILES_TEST_WEBDAV_PASSWORD"])))
    func createStorage(_ type: String, _ config: String) async throws -> Int {
        let stores = try await client.query(
            """
            INSERT INTO inkcre.storages(type,nickname,config)
            VALUES (\(type),\(UUID().uuidString),\(config)::jsonb)
            RETURNING id
            """)
        return try #require(try await stores.decode(Int.self).first { _ in true })
    }
    let firstMember = try await createStorage("webdav", webDAVConfig)
    let secondMember = try await createStorage("webdav", webDAVConfig)
    let otherMember = try await createStorage("webdav", webDAVConfig)
    let members = [firstMember, secondMember]
    let poolConfig = try FileJSON.encode(["storage_ids": members])
    let storage = try await createStorage("writable_pool", poolConfig)
    let mixed = try await createStorage(
        "writable_pool", try FileJSON.encode(["storage_ids": [firstMember, -4]]))
    let manager = FileManager.default
    let temp = manager.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent(UUID().uuidString)
    let directory = temp.appendingPathComponent("source")
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: temp) }

    let original = directory.appendingPathComponent("原件 #1.md")
    let smallBytes = Data("# 初版\n\n原文件正文。".utf8)
    try smallBytes.write(to: original)
    try await repository.prepare()
    let source = try await repository.createDirectory(path: directory.path)
    _ = try await DirectoryScanner.scan(source: source, repository: repository)
    let record = try #require(try await repository.records(source: source).first)
    #expect(try await repository.archives(for: record).isEmpty)
    #expect(try await repository.archiveStorageOptions().contains { $0.id == storage })

    await #expect(throws: PeerError.self) {
        try await repository.archiveOriginal(
            record, source: source, directory: directory, storageID: mixed)
    }
    #expect(try await repository.archives(for: record).isEmpty)

    async let one = repository.archiveOriginal(
        record, source: source, directory: directory, storageID: storage)
    async let two = repository.archiveOriginal(
        record, source: source, directory: directory, storageID: storage)
    let (first, duplicate) = try await (one, two)
    #expect(first.id == duplicate.id)
    #expect(members.contains(first.storage))
    let directReplay = try await repository.archiveOriginal(
        record, source: source, directory: directory, storageID: first.storage)
    #expect(directReplay.id == first.id)

    // The second version exceeds the extractor limit and still has independently usable bytes.
    let largeFile = temp.appendingPathComponent("expected")
    try smallBytes.write(to: largeFile)
    let handle = try FileHandle(forWritingTo: largeFile)
    try handle.seek(toOffset: UInt64(69 * 1_024 * 1_024))
    try handle.write(contentsOf: Data("末端".utf8))
    try handle.close()
    try manager.removeItem(at: original)
    try manager.copyItem(at: largeFile, to: original)
    _ = try await DirectoryScanner.scan(source: source, repository: repository)
    let oversized = try #require(try await repository.records(source: source).first)
    #expect(oversized.metadata.issue != nil)
    let second = try await repository.archiveOriginal(
        oversized, source: source, directory: directory, storageID: storage)
    #expect(second.id != first.id)
    #expect(second.metadata.bytes > FileExtractor.maximumInputBytes)
    #expect(members.contains(second.storage))

    let replacementConfig = try FileJSON.encode(["storage_ids": [otherMember]])
    try await client.query(
        "UPDATE inkcre.storages SET config=\(replacementConfig)::jsonb WHERE id=\(storage)"
    )

    try manager.removeItem(at: original)
    _ = try await DirectoryScanner.scan(source: source, repository: repository)
    let freshDB = PeerDatabase()
    let reopened = LocalFilesRepository(target: target, password: password, database: freshDB)
    let missing = try #require(try await reopened.records(source: source).first)
    #expect(missing.id == record.id && !missing.metadata.available)
    #expect(try await reopened.content(for: missing) == String(decoding: smallBytes, as: UTF8.self))
    let versions = try await reopened.archives(for: missing)
    #expect(versions.map(\.id) == [second.id, first.id])

    let output = temp.appendingPathComponent("restored.md")
    try await reopened.saveArchive(try #require(versions.last), for: missing, to: output)
    #expect(try Data(contentsOf: output) == smallBytes)
    try await reopened.saveArchive(try #require(versions.first), for: missing, to: output)
    #expect(manager.contentsEqual(atPath: output.path, andPath: largeFile.path))
}
