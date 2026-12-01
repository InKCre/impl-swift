import Capture
import Foundation
import PeerCore
import PostgresNIO
import Security
import Testing

@Test(.enabled(if: ProcessInfo.processInfo.environment["INKCRE_CAPTURE_TEST_DATABASE"] != nil))
func nativeTransactionCommitsOriginalImageOnceAndRecoversAfterRestart() async throws {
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
    #expect(results.allSatisfy { $0 == result })
    let rows = try await pg.query(
        """
        WITH RECURSIVE captured(id) AS (SELECT \(result.rootBlockID)::integer UNION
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

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let service = "dev.inkcre.native.acceptance.\(UUID().uuidString)"
    let credentials = CredentialStore(service: service)
    let connections = ConnectionSettings(url: directory.appendingPathComponent("connection.json"))
    try await connections.save(target)
    try credentials.save(password, for: target.id)
    defer {
        SecItemDelete(
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
                as CFDictionary)
        try? FileManager.default.removeItem(at: directory)
    }
    // Commit has happened but the local process has not observed its response.
    let store = try CaptureStore(url: directory.appendingPathComponent("capture.sqlite"))
    _ = try await store.freeze(CaptureRecord(payload: payload), target: target)
    _ = try await store.markDispatch(payload.submissionID)
    let reopened = try CaptureStore(url: directory.appendingPathComponent("capture.sqlite"))
    try await CaptureQueue(
        store: reopened, connections: connections, credentials: credentials, writer: writer
    ).process(
        force: true)
    let recovered = try #require(try await reopened.record(payload.submissionID))
    #expect(recovered.state == .confirmed && recovered.payload == nil)
    #expect(recovered.result == result)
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
    try await pg.query("DELETE FROM inkcre.blocks WHERE id=\(result.rootBlockID)")
    #expect(try await writer.recover(record, secret: password) == nil)
    // A locally confirmed capture is never queued again, even if its shared root is deleted.
    #expect(try await reopened.pendingRecords().isEmpty)
    try await pg.query(
        "UPDATE inkcre.extension_peer_participations SET enabled=false WHERE peer_id=\(target.peerID)"
    )
    do {
        _ = try await writer.submit(record, secret: password)
        Issue.record("停用后不得继续共享写入")
    } catch PeerError.needsAction(let message) { #expect(message.contains("停用")) }
    await #expect(throws: PeerError.self) {
        _ = try await writer.submit(record, secret: password)
    }
    try await pg.query(
        "DELETE FROM inkcre.extension_peer_participations WHERE peer_id=\(target.peerID)")
    await #expect(throws: PeerError.self) {
        _ = try await writer.submit(record, secret: password)
    }
    let removed = try await pg.query(
        "SELECT count(*) FROM inkcre.extension_peer_participations WHERE peer_id=\(target.peerID)"
    ).decode(Int.self).first { _ in true }
    #expect(removed == 0)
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
        "DELETE FROM inkcre.extension_peer_participations WHERE peer_id=\(first.peerID)")
    await #expect(throws: PeerError.self) {
        _ = try await writer.submit(firstRecord, secret: password)
    }
    let removedBeforeFirstJoin = try await pg.query(
        "SELECT count(*) FROM inkcre.extension_peer_participations WHERE peer_id=\(first.peerID)"
    ).decode(Int.self).first { _ in true }
    #expect(removedBeforeFirstJoin == 0)
    try await database.useBundledVersion(
        CaptureWriter.descriptor, target: first, password: password)
    _ = try await writer.submit(firstRecord, secret: password)
    try await pg.query(
        "UPDATE inkcre.extension_peer_participations SET version='0.0.9',enabled=false WHERE peer_id=\(first.peerID)"
    )
    await #expect(throws: PeerError.self) {
        try await database.join(first, password: password, extension: CaptureWriter.descriptor)
    }
    let old = try await pg.query(
        "SELECT version,enabled FROM inkcre.extension_peer_participations WHERE peer_id=\(first.peerID)"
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

@Test(.enabled(if: ProcessInfo.processInfo.environment["INKCRE_CAPTURE_TEST_DATABASE"] != nil))
func explicitBundledSelectionPreservesSchemaOnlyForTheSameCoordinates() async throws {
    let env = ProcessInfo.processInfo.environment
    let target = ConnectionTarget(
        host: "127.0.0.1", port: Int(env["INKCRE_CAPTURE_TEST_PORT"] ?? "5432")!,
        database: try #require(env["INKCRE_CAPTURE_TEST_DATABASE"]), username: "inkcre_core",
        tls: .disable)
    let password = try #require(env["INKCRE_CAPTURE_TEST_PASSWORD"])
    let database = PeerDatabase()
    let native = CaptureWriter.descriptor
    let schema = #"{"type":"object","required":["shared_key"]}"#
    try await database.useBundledVersion(native, target: target, password: password)
    let pg = try await database.client(for: target, password: password)
    let previousSelections: [(String?, String, String?)] = [
        (native.distribution, native.version, schema),
        (native.distribution, "0.0.9", schema),
        ("python", native.version, schema),
        (nil, native.version, nil),
    ]
    for (distribution, version, previousSchema) in previousSelections {
        try await pg.query(
            """
            UPDATE inkcre.extension_peer_participations
            SET distribution=\(distribution),version=\(version),config_schema=\(previousSchema)::jsonb,enabled=false
            WHERE name=\(native.name) AND peer_id=\(target.peerID)
            """)
        try await database.useBundledVersion(native, target: target, password: password)
        let selection = try #require(
            try await pg.query(
                """
                SELECT distribution,version,enabled,config_schema IS NOT DISTINCT FROM \(schema)::jsonb,
                       config_schema IS NULL
                FROM inkcre.extension_peer_participations WHERE name=\(native.name) AND peer_id=\(target.peerID)
                """
            )
            .decode((String, String, Bool, Bool, Bool).self).first { _ in true })
        let sameCoordinates = distribution == native.distribution && version == native.version
        #expect(selection.0 == native.distribution && selection.1 == native.version && selection.2)
        #expect(selection.3 == sameCoordinates)
        #expect(selection.4 == !sameCoordinates)
    }
    await database.shutdown()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["INKCRE_CAPTURE_TEST_DATABASE"] != nil))
func authorizingAnotherPeerOnTheSameConnectionRegistersAndRenewsItsOwnLease() async throws {
    let env = ProcessInfo.processInfo.environment
    let original = ConnectionTarget(
        host: "127.0.0.1", port: Int(env["INKCRE_CAPTURE_TEST_PORT"] ?? "5432")!,
        database: try #require(env["INKCRE_CAPTURE_TEST_DATABASE"]), username: "inkcre_core",
        tls: .disable)
    let password = try #require(env["INKCRE_CAPTURE_TEST_PASSWORD"])
    let database = PeerDatabase()

    try await database.register(original, password: password)
    let oldClient = try await database.client(for: original, password: password)
    var renamed = original
    renamed.name = "已重命名"
    #expect(try await database.authorize(renamed, password: password) === oldClient)

    let replacement = ConnectionTarget(
        id: original.id, host: original.host, port: original.port, database: original.database,
        username: original.username, tls: original.tls)
    let newClient = try await database.authorize(replacement, password: password)
    #expect(newClient !== oldClient)
    try await database.register(replacement, password: password)
    let registered = try await newClient.query(
        "SELECT count(*) FROM inkcre.peers WHERE id=\(replacement.peerID)"
    ).decode(Int.self).first { _ in true }
    #expect(registered == 1)

    try await newClient.query(
        "UPDATE inkcre.peers SET lease_expires_at=now()-interval '1 second' WHERE id IN (\(original.peerID),\(replacement.peerID))"
    )
    #expect(await database.renewLeases().isEmpty)
    let online = try await newClient.query(
        "SELECT id FROM inkcre.peers WHERE id IN (\(original.peerID),\(replacement.peerID)) AND lease_expires_at > now()"
    ).decode(UUID.self).first { _ in true }
    #expect(online == replacement.peerID)
    let oldOnline = try await newClient.query(
        "SELECT lease_expires_at > now() FROM inkcre.peers WHERE id=\(original.peerID)"
    ).decode(Bool.self).first { _ in true }
    #expect(oldOnline == false)
    await database.shutdown()
}
