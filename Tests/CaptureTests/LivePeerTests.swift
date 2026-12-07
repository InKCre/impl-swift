import CSQLite
import Foundation
import PeerCore
import PostgresNIO
import Security
import Testing

@testable import Capture

@Test(.enabled(if: ProcessInfo.processInfo.environment["INKCRE_CAPTURE_TEST_DATABASE"] != nil))
func legacyFrozenAndConfirmedCapturesKeepTheirGraphAndRecovery() async throws {
    let env = ProcessInfo.processInfo.environment
    let target = ConnectionTarget(
        host: "127.0.0.1", port: Int(env["INKCRE_CAPTURE_TEST_PORT"] ?? "5432")!,
        database: try #require(env["INKCRE_CAPTURE_TEST_DATABASE"]), username: "inkcre_core",
        tls: .disable)
    let password = try #require(env["INKCRE_CAPTURE_TEST_PASSWORD"])
    let database = PeerDatabase()
    let writer = CaptureWriter(database: database)
    let pg = try await database.client(for: target, password: password)
    struct Fixture: Decodable { let payload: CapturePayload }
    let fixtureURL = try #require(
        Bundle.module.url(
            forResource: "capture-v1", withExtension: "json", subdirectory: "Fixtures"))
    let fixture = try CaptureJSON.decode([Fixture].self, from: Data(contentsOf: fixtureURL))[1]
    let payload = CapturePayload(
        entry: .paste, origin: fixture.payload.origin, materials: fixture.payload.materials,
        annotation: fixture.payload.annotation)
    var record = CaptureRecord(payload: payload)
    record.target = target
    let submission = record
    async let a = writer.submit(submission, secret: password)
    async let b = writer.submit(submission, secret: password)
    async let c = writer.submit(submission, secret: password)
    let results = try await [a, b, c]
    let result = try #require(results.first)
    let rootID = try #require(result.blockIDs.first)
    #expect(results.allSatisfy { $0 == result })
    let rows = try await pg.query(
        """
        WITH RECURSIVE captured(id) AS (SELECT \(rootID)::integer UNION
          SELECT to_ FROM inkcre.relations JOIN captured ON from_=captured.id)
        SELECT b.resolver,b.content,s.data FROM inkcre.blocks b JOIN captured USING(id)
          LEFT JOIN inkcre.storage_blobs s ON s.id=CASE WHEN b.storage=-4 THEN (b.content::jsonb->>'blob_id')::uuid END
        """)
    var blockCount = 0
    for try await (resolver, content, bytes) in rows.decode((String, String, Data?).self) {
        blockCount += 1
        if resolver == "core.image.v1" { #expect(bytes == payload.materials[1].data) }
        if resolver == "core.text.v1" {
            #expect([payload.materials[0].text, payload.annotation].contains(content))
        }
    }
    #expect(blockCount == 5)

    let fixtureKeychain = try CredentialStoreTests.Fixture()
    let directory = fixtureKeychain.directory
    let credentials = CredentialStore(
        service: "dev.inkcre.legacy.acceptance.\(UUID())", keychain: fixtureKeychain.keychain)
    let connections = ConnectionSettings(url: directory.appendingPathComponent("connection.json"))
    try await connections.save(target)
    try credentials.save(password, for: target.id)

    // The old writer committed and the old process lost the response. The SQLite record
    // has the legacy representation, as do a first-time pending row and a confirmed row.
    var unknown = record
    unknown.state = .unknown
    unknown.attempts = 1
    var pending = CaptureRecord(payload: CapturePayload(materials: [Material(text: "旧版首次待办")]))
    pending.state = .pending
    pending.target = target
    var confirmed = CaptureRecord()
    confirmed.state = .confirmed
    confirmed.target = target
    confirmed.payload = nil
    confirmed.result = CaptureResult(
        submissionID: confirmed.id, rootBlockID: rootID, committedAt: result.committedAt)
    let file = directory.appendingPathComponent("capture.sqlite")
    try makeLegacyCaptureQueue(at: file, records: [unknown, pending, confirmed])
    let reopened = try CaptureStore(url: file)
    #expect(try await reopened.record(unknown.id)?.directGraphV1?.reservation?.ids == nil)
    try await CaptureQueue(
        store: reopened, connections: connections, credentials: credentials, writer: writer
    ).process(force: true)
    let recovered = try #require(try await reopened.record(payload.submissionID))
    #expect(recovered.state == .confirmed && recovered.payload == nil)
    #expect(recovered.result == result)
    #expect(try await reopened.record(confirmed.id)?.result == confirmed.result)
    let pendingRoot = try #require(try await reopened.record(pending.id)?.result?.blockIDs.first)
    let resolver = try await pg.query("SELECT resolver FROM inkcre.blocks WHERE id=\(pendingRoot)")
        .decode(String.self).first { _ in true }
    #expect(resolver == "extensions.capture.capture.v1")
    try await database.useBundledVersion(
        CaptureWriter.descriptor, target: target, password: password)

    var changed = payload
    changed.annotation = "另一份材料"
    var conflict = CaptureRecord(payload: changed)
    conflict.target = target
    await #expect(throws: PeerError.self) {
        _ = try await writer.submit(conflict, secret: password)
    }

    let before = try await pg.query(
        "SELECT count(*) FROM inkcre.blocks WHERE content='must rollback'"
    ).decode(Int.self).first {
        _ in true
    }
    await #expect(throws: (any Error).self) {
        try await pg.withTransaction(logger: PeerDatabase.logger) { connection in
            _ = try await InfoBase.persist(
                blocks: [GraphBlock(id: -1, resolver: "core.text.v1", content: "must rollback")],
                relations: [GraphRelation(from_: -1, to_: -999, content: "invalid")], blobs: [:],
                on: connection)
        }
    }
    let after = try await pg.query(
        "SELECT count(*) FROM inkcre.blocks WHERE content='must rollback'"
    ).decode(Int.self).first {
        _ in
        true
    }
    #expect(before == after)
    try await pg.query("DELETE FROM inkcre.blocks WHERE id=\(rootID)")
    #expect(try await writer.recover(record, secret: password) == nil)
    // A locally confirmed capture is never queued again, even if its shared root is deleted.
    #expect(try await reopened.pendingRecords().isEmpty)
    try await pg.query(
        """
        SELECT inkcre.patch_extension_installation(
            \(CaptureWriter.descriptor.name), \(target.peerID), '{"enabled":false}', '{}')
        """
    )
    do {
        _ = try await writer.submit(record, secret: password)
        Issue.record("停用后不得继续共享写入")
    } catch PeerError.needsAction(let message) { #expect(message.contains("停用")) }
    await #expect(throws: PeerError.self) {
        _ = try await writer.submit(record, secret: password)
    }
    try await pg.query(
        "SELECT inkcre.patch_extension_installation(\(CaptureWriter.descriptor.name), \(target.peerID), NULL, '{}')"
    )
    await #expect(throws: PeerError.self) {
        _ = try await writer.submit(record, secret: password)
    }
    let removed = try await pg.query(
        "SELECT installations ? \(target.peerID)::uuid::text FROM inkcre.extensions WHERE name=\(CaptureWriter.descriptor.name)"
    ).decode(Bool.self).first { _ in true }
    #expect(removed == false)
    // An explicit enable is allowed to create a first participation before Capture starts.
    try await database.useBundledVersion(
        CaptureWriter.descriptor, target: target, password: password)
    _ = try await writer.submit(record, secret: password)
    let first = ConnectionTarget(
        host: target.host, port: target.port, database: target.database, username: target.username,
        tls: target.tls)
    try await database.useBundledVersion(
        CaptureWriter.descriptor, target: first, password: password)
    var firstRecord = CaptureRecord(payload: CapturePayload(materials: [Material(text: "首次准入")]))
    firstRecord.target = first
    try await pg.query(
        "SELECT inkcre.patch_extension_installation(\(CaptureWriter.descriptor.name), \(first.peerID), NULL, '{}')"
    )
    await #expect(throws: PeerError.self) {
        _ = try await writer.submit(firstRecord, secret: password)
    }
    let removedBeforeFirstJoin = try await pg.query(
        """
        SELECT installations ? \(first.peerID)::uuid::text,
               installations ? \(target.peerID)::uuid::text
        FROM inkcre.extensions WHERE name=\(CaptureWriter.descriptor.name)
        """
    ).decode((Bool, Bool).self).first { _ in true }
    #expect(removedBeforeFirstJoin?.0 == false && removedBeforeFirstJoin?.1 == true)
    try await database.useBundledVersion(
        CaptureWriter.descriptor, target: first, password: password)
    _ = try await writer.submit(firstRecord, secret: password)
    try await pg.query(
        """
        SELECT inkcre.patch_extension_installation(
            \(CaptureWriter.descriptor.name), \(first.peerID), '{"version":"0.0.9","enabled":false}', '{}')
        """)
    await #expect(throws: PeerError.self) {
        try await database.join(first, password: password, extension: CaptureWriter.descriptor)
    }
    let old = try await pg.query(
        """
        SELECT entry->>'version', (entry->>'enabled')::boolean
        FROM inkcre.extensions
        CROSS JOIN LATERAL (SELECT installations -> \(first.peerID)::uuid::text AS entry) AS selected
        WHERE name=\(CaptureWriter.descriptor.name)
        """
    )
    .decode((String, Bool).self).first { _ in true }
    #expect(old?.0 == "0.0.9" && old?.1 == false)
    try await database.useBundledVersion(
        CaptureWriter.descriptor, target: first, password: password)
    try await database.join(first, password: password, extension: CaptureWriter.descriptor)
    let registeredVersion = try await pg.query(
        "SELECT xmin::text FROM inkcre.peers WHERE id=\(first.peerID)"
    )
    .decode(String.self).first { _ in true }
    try await database.register(first, password: password)
    let unchangedVersion = try await pg.query(
        "SELECT xmin::text FROM inkcre.peers WHERE id=\(first.peerID)"
    )
    .decode(String.self).first { _ in true }
    #expect(registeredVersion == unchangedVersion)
    try await pg.query(
        "UPDATE inkcre.peers SET lease_expires_at=now()-interval '1 second' WHERE id IN (\(first.peerID),\(target.peerID))"
    )
    #expect(await database.renewLeases().isEmpty)
    let online = try await pg.query(
        "SELECT count(*) FROM inkcre.peers WHERE id IN (\(first.peerID),\(target.peerID)) AND lease_expires_at > now()"
    )
    .decode(Int.self).first { _ in true }
    #expect(online == 2)
    await database.shutdown()
}

// Writes the pre-upgrade SQLite envelope before opening it with the current store.
private func makeLegacyCaptureQueue(at url: URL, records: [CaptureRecord]) throws {
    var handle: OpaquePointer?
    try #require(sqlite3_open(url.path, &handle) == SQLITE_OK)
    let db = try #require(handle)
    defer { sqlite3_close(db) }
    try #require(
        sqlite3_exec(
            db,
            "CREATE TABLE records (id TEXT PRIMARY KEY, body BLOB NOT NULL); PRAGMA user_version=1;",
            nil, nil, nil) == SQLITE_OK)
    for record in records {
        let body = try CaptureJSON.encode(record)
        var statement: OpaquePointer?
        try #require(
            sqlite3_prepare_v2(
                db, "INSERT INTO records VALUES (?,?)", -1, &statement, nil) == SQLITE_OK)
        let insert = try #require(statement)
        defer { sqlite3_finalize(insert) }
        try #require(
            record.id.uuidString.withCString {
                sqlite3_bind_text(
                    insert, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            } == SQLITE_OK)
        try #require(
            body.withUnsafeBytes {
                sqlite3_bind_blob(insert, 2, $0.baseAddress, Int32($0.count), nil) == SQLITE_OK
                    && sqlite3_step(insert) == SQLITE_DONE
            })
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["INKCRE_CAPTURE_TEST_DATABASE"] != nil))
func directCaptureCommitsOnceAndRecoversOriginalResultsAfterMissingAcknowledgement() async throws {
    let env = ProcessInfo.processInfo.environment
    let target = ConnectionTarget(
        host: "127.0.0.1", port: try #require(Int(env["INKCRE_CAPTURE_TEST_PORT"] ?? "5432")),
        database: try #require(env["INKCRE_CAPTURE_TEST_DATABASE"]), username: "inkcre_core",
        tls: .disable)
    let other = ConnectionTarget(host: "127.0.0.1", database: "different", username: "inkcre_core")
    let password = try #require(env["INKCRE_CAPTURE_TEST_PASSWORD"])
    let keychain = try CredentialStoreTests.Fixture()
    let credentials = CredentialStore(
        service: "dev.inkcre.direct.\(UUID())", keychain: keychain.keychain)
    let connections = ConnectionSettings(
        url: keychain.directory.appendingPathComponent("connection.json"))
    let file = keychain.directory.appendingPathComponent("capture.sqlite")
    try await connections.save(target)
    try credentials.save(password, for: target.id)

    let database = PeerDatabase()
    let writer = CaptureWriter(database: database)
    let dropped = DropCaptureAcknowledgement(writer: writer)
    let store = try CaptureStore(url: file)
    let marker = "Original \(UUID())"
    let png = try #require(
        Data(
            base64Encoded:
                "iVBORw0KGgoAAAANSUhEUgAAAAUAAAAHCAIAAABPxRC5AAAAE0lEQVR4nGPkUbJgQAJMyBwa8AEvKAB0sOhdcgAAAABJRU5ErkJggg=="
        ))
    let payload = CapturePayload(
        entry: .paste, origin: CaptureOrigin(url: "https://example.test/article"),
        materials: [Material(text: marker), Material(image: png, mimeType: "image/png")],
        annotation: "附注")
    let frozen = try await store.freeze(CaptureRecord(payload: payload), target: target)
    try await CaptureQueue(
        store: store, connections: connections, credentials: credentials, writer: dropped
    ).process(force: true)
    let beforeRestart = try #require(try await store.record(frozen.id))
    let reserved = try #require(beforeRestart.directGraphV1?.reservation?.ids)
    #expect(beforeRestart.state == .unknown && beforeRestart.payload != nil)
    #expect(reserved.count == 4 && reserved.allSatisfy { $0 > 0 })
    let results = try #require(await dropped.results)
    #expect(results.0 == results.1 && results.0.blockIDs == Array(reserved.prefix(2)))
    await database.shutdown()

    let reopened = try CaptureStore(url: file)
    try await connections.save(other)
    let restarted = PeerDatabase()
    let recoveryWriter = CaptureWriter(database: restarted)
    let pg = try await restarted.client(for: target, password: password)
    let blocks = try await pg.query(
        """
        SELECT b.id, b.resolver, b.content, s.data FROM inkcre.blocks b
        LEFT JOIN inkcre.storage_blobs s ON s.id=CASE WHEN b.storage=-4 THEN (b.content::jsonb->>'blob_id')::uuid END
        WHERE b.id=ANY(\(reserved)::integer[]) ORDER BY b.id
        """)
    var resolvers: [String] = []
    for try await (id, resolver, content, bytes) in blocks.decode((Int, String, String, Data?).self)
    {
        resolvers.append(resolver)
        if id == reserved[0] { #expect(content == marker) }
        if id == reserved[1] { #expect(bytes == png) }
        if id == reserved[2] { #expect(content == "附注") }
        if id == reserved[3] { #expect(content == "<https://example.test/article>") }
    }
    #expect(
        resolvers.sorted() == ["core.image.v1", "core.markdown.v1", "core.text.v1", "core.text.v1"])
    let relations = try await pg.query(
        "SELECT from_, to_, content FROM inkcre.relations WHERE from_=ANY(\(reserved)::integer[])")
    var actual: Set<String> = []
    for try await (from, to, content) in relations.decode((Int, Int, String).self) {
        actual.insert("\(from) \(to) \(content)")
    }
    #expect(
        actual
            == Set(
                reserved.prefix(2).flatMap {
                    ["\($0) \(reserved[2]) annotation", "\($0) \(reserved[3]) origin"]
                }))
    let copies = try await pg.query("SELECT count(*) FROM inkcre.blocks WHERE content=\(marker)")
        .decode(Int.self).first { _ in true }
    #expect(copies == 1)

    // Activity in the library between commit and recovery must not recreate deleted content.
    try await pg.query("DELETE FROM inkcre.blocks WHERE id=\(reserved[0])")
    let queue = CaptureQueue(
        store: reopened, connections: connections, credentials: credentials, writer: recoveryWriter)
    try await queue.process(force: true)
    let confirmed = try #require(try await reopened.record(frozen.id))
    #expect(confirmed.state == .confirmed && confirmed.attempts == 1 && confirmed.payload == nil)
    #expect(confirmed.target == target && confirmed.result == results.0)
    #expect(try await connections.load() == other)
    let deletedStillAbsent = try await pg.query(
        "SELECT count(*) FROM inkcre.blocks WHERE id=\(reserved[0])"
    )
    .decode(Int.self).first { _ in true }
    #expect(deletedStillAbsent == 0)
    await restarted.shutdown()
}

@Test(
    .enabled(if: ProcessInfo.processInfo.environment["INKCRE_CAPTURE_RESET_TEST_DATABASE"] != nil))
func resetBlockSequenceCannotConfirmUsingSomeoneElsesReusedID() async throws {
    let env = ProcessInfo.processInfo.environment
    let name = try #require(env["INKCRE_CAPTURE_RESET_TEST_DATABASE"])
    try #require(name != env["INKCRE_CAPTURE_TEST_DATABASE"])
    let owner = try #require(env["INKCRE_CAPTURE_RESET_TEST_OWNER"])
    let password = try #require(env["INKCRE_CAPTURE_TEST_PASSWORD"])
    let target = ConnectionTarget(
        host: "127.0.0.1", port: try #require(Int(env["INKCRE_CAPTURE_TEST_PORT"] ?? "5432")),
        database: name, username: "inkcre_core", tls: .disable)
    let database = PeerDatabase()
    let writer = CaptureWriter(database: database)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .appendingPathComponent("capture.sqlite")
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    let store = try CaptureStore(url: file)
    let material = "需要保留的原始内容"
    let draft = CaptureRecord(payload: CapturePayload(materials: [Material(text: material)]))
    let frozen = try await store.freeze(draft, target: target)
    let reservation = try await writer.reserveBlockIDs(frozen, credentials: .password(password))
    let dispatched = try await store.markDispatch(frozen.id, reservation: reservation)
    let original = try await writer.submit(dispatched, secret: password)
    let id = try #require(original.blockIDs.first)

    // The development reset rotates the sequence. A new capture can then receive the same number.
    var adminTarget = target
    adminTarget.username = owner
    let admin = PeerDatabase()
    let pg = try await admin.client(
        for: adminTarget, password: env["INKCRE_CAPTURE_RESET_TEST_OWNER_PASSWORD"] ?? "")
    try await pg.query("TRUNCATE TABLE inkcre.blocks RESTART IDENTITY CASCADE")
    try await pg.query("SELECT setval(pg_get_serial_sequence('inkcre.blocks','id'),\(id),false)")
    let unrelated = "重置后创建的其他内容"
    let newIDs = try await pg.query(
        "INSERT INTO inkcre.blocks(resolver,content) VALUES ('core.text.v1',\(unrelated)) RETURNING id"
    )
    #expect(try await newIDs.decode(Int.self).first { _ in true } == id)

    let reopened = try CaptureStore(url: file)
    let record = try #require(try await reopened.record(frozen.id))
    do {
        _ = try await writer.recover(record, secret: password)
        Issue.record("相同数字 ID 指向新内容时不应确认原待办")
    } catch PeerError.needsAction(let message) {
        #expect(message.contains("已重置"))
    }
    do {
        _ = try await writer.submit(record, secret: password)
        Issue.record("重置后的原待办不应改写新内容")
    } catch PeerError.needsAction(let message) {
        #expect(message.contains("已重置"))
    }
    let stillThere = try await pg.query("SELECT content FROM inkcre.blocks WHERE id=\(id)")
    #expect(try await stillThere.decode(String.self).first { _ in true } == unrelated)
    let retained = try #require(try await reopened.record(frozen.id))
    #expect(retained.payload?.materials.first?.text == material)
    #expect(retained.result == nil)
    await admin.shutdown()
    await database.shutdown()
}

private actor DropCaptureAcknowledgement: CaptureWriting {
    private let writer: CaptureWriter
    var results: (CaptureResult, CaptureResult)?
    init(writer: CaptureWriter) { self.writer = writer }

    func prepare(_ record: CaptureRecord, credentials: DatabaseCredentials) async throws {
        try await writer.prepare(record, credentials: credentials)
    }

    func reserveBlockIDs(_ record: CaptureRecord, credentials: DatabaseCredentials) async throws
        -> BlockIDReservation
    {
        try await writer.reserveBlockIDs(record, credentials: credentials)
    }

    func recover(_ record: CaptureRecord, credentials: DatabaseCredentials) async throws
        -> CaptureResult?
    {
        try await writer.recover(record, credentials: credentials)
    }

    func submit(_ record: CaptureRecord, credentials: DatabaseCredentials) async throws
        -> CaptureResult
    {
        async let first = writer.submit(record, credentials: credentials)
        async let concurrent = writer.submit(record, credentials: credentials)
        results = try await (first, concurrent)
        throw PeerError.outcomeUnknown
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["INKCRE_CAPTURE_TEST_DATABASE"] != nil))
func cancellingAStalledQueryReleasesItsConnectionAndRollsBack() async throws {
    let env = ProcessInfo.processInfo.environment
    let target = ConnectionTarget(
        host: "127.0.0.1", port: Int(env["INKCRE_CAPTURE_TEST_PORT"] ?? "5432")!,
        database: try #require(env["INKCRE_CAPTURE_TEST_DATABASE"]), username: "inkcre_core",
        tls: .disable)
    let password = try #require(env["INKCRE_CAPTURE_TEST_PASSWORD"])
    let database = PeerDatabase()
    let marker = "cancel-\(UUID().uuidString)"
    let sleepingQuery = "SELECT pg_sleep(600) /* \(marker) */"
    let blocked = Task {
        try await database.withConnection(for: target, password: password) { connection in
            try await connection.withTransaction(logger: PeerDatabase.logger) { connection in
                try await connection.query(
                    "INSERT INTO inkcre.blocks(resolver,content) VALUES ('core.text.v1',\(marker))",
                    logger: PeerDatabase.logger)
                let rows = try await connection.query(
                    PostgresQuery(unsafeSQL: sleepingQuery), logger: PeerDatabase.logger)
                for try await _ in rows {}
            }
        }
    }
    let pg = try await database.client(for: target, password: password)
    var active = false
    for _ in 0..<100 {
        let rows = try await pg.query(
            "SELECT count(*)::integer FROM pg_stat_activity WHERE datname=current_database() AND query=\(sleepingQuery) AND state='active'"
        )
        for try await count in rows.decode(Int.self) { active = count > 0 }
        if active { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(active)
    let start = ContinuousClock.now
    blocked.cancel()
    do {
        try await blocked.value
        Issue.record("Cancelled transaction unexpectedly completed")
    } catch {}
    #expect(start.duration(to: .now) < .seconds(2))
    let count = try await database.withConnection(for: target, password: password) { connection in
        let rows = try await connection.query(
            "SELECT count(*)::integer FROM inkcre.blocks WHERE content=\(marker)",
            logger: PeerDatabase.logger)
        for try await count in rows.decode(Int.self) { return count }
        return -1
    }
    #expect(count == 0)
    await database.shutdown()
}
