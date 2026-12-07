import Capture
import CoreGraphics
import Foundation
import ImageIO
import PeerCore
import PostgresNIO
import Security
import Testing
import UniformTypeIdentifiers

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["INKCRE_CAPTURE_TEST_DATABASE"] != nil
            && ProcessInfo.processInfo.environment["INKCRE_CAPTURE_TEST_WEBDAV_ENDPOINT"] != nil))
func captureQueuesImagesInConcreteWritableStorageAndReadsOriginalBytes() async throws {
    let env = ProcessInfo.processInfo.environment
    let target = ConnectionTarget(
        host: "127.0.0.1", port: try #require(Int(env["INKCRE_CAPTURE_TEST_PORT"] ?? "5432")),
        database: try #require(env["INKCRE_CAPTURE_TEST_DATABASE"]), username: "inkcre_core",
        tls: .disable)
    let password = try #require(env["INKCRE_CAPTURE_TEST_PASSWORD"])
    let endpoint = try #require(env["INKCRE_CAPTURE_TEST_WEBDAV_ENDPOINT"])
    let user = try #require(env["INKCRE_CAPTURE_TEST_WEBDAV_USERNAME"])
    let webDAVPassword = try #require(env["INKCRE_CAPTURE_TEST_WEBDAV_PASSWORD"])
    let db = PeerDatabase()
    let pg = try await db.client(for: target, password: password)
    let writer = CaptureWriter(database: db)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let service = "dev.inkcre.capture-storage.acceptance.\(UUID().uuidString)"
    let credentials = CredentialStore(service: service)
    let connections = ConnectionSettings(url: directory.appendingPathComponent("connection.json"))
    defer {
        SecItemDelete(
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
                as CFDictionary)
        try? FileManager.default.removeItem(at: directory)
    }
    try await connections.save(target)
    try credentials.save(password, for: target.id)

    func createStorage(_ type: String, config: String) async throws -> Int32 {
        let rows = try await pg.query(
            """
            INSERT INTO inkcre.storages(type,nickname,config)
            VALUES (\(type),\(UUID().uuidString),\(config)::jsonb) RETURNING id
            """)
        return try #require(try await rows.decode(Int32.self).first { _ in true })
    }
    let config = try JSONEncoder().encode([
        "endpoint": endpoint, "username": user, "password": webDAVPassword,
    ])
    let webDAV = try await createStorage("webdav", config: String(decoding: config, as: UTF8.self))
    let postgres = try await createStorage("postgresql_binary", config: "{}")
    let webDAVPool = try await createStorage(
        "writable_pool", config: "{\"storage_ids\":[\(webDAV)]}")
    let postgresPool = try await createStorage(
        "writable_pool", config: "{\"storage_ids\":[\(postgres)]}")
    let invalidPool = try await createStorage(
        "writable_pool", config: "{\"storage_ids\":[\(webDAV),-1]}")

    let mixedPool = try await createStorage(
        "writable_pool", config: "{\"storage_ids\":[\(webDAV),\(postgres)]}")
    let imageData = try makeStorageTestPNG()
    let image = Material(image: imageData, mimeType: "image/png")

    let urlOnDisk = directory.appendingPathComponent("capture.sqlite")
    let store = try CaptureStore(url: urlOnDisk)
    let reopened = try CaptureStore(url: urlOnDisk)
    let queue = CaptureQueue(
        store: reopened, connections: connections, credentials: credentials, writer: writer)
    for (requested, members) in [
        (webDAV, [webDAV]), (webDAVPool, [webDAV]), (postgresPool, [postgres]),
        (mixedPool, [webDAV, postgres]),
    ] {
        let draft = CaptureRecord(payload: CapturePayload(entry: .paste, materials: [image]))
        let pending = try await store.freeze(draft, target: target, imageStorageID: requested)
        #expect(try await reopened.record(pending.id)?.imageStorageID == requested)
        try await queue.process(force: true)
        let saved = try #require(try await reopened.record(pending.id))
        #expect(saved.state == .confirmed && saved.payload == nil, "\(saved.message ?? "")")
        let result = try #require(saved.result)
        #expect(try await writer.submit(pending, secret: password) == result)
        #expect(try await writer.recover(pending, secret: password) == result)
        let rows = try await pg.query(
            """
            SELECT b.storage,b.content FROM inkcre.relations r
             JOIN inkcre.relations c ON c.from_=r.to_ AND c.content='content'
             JOIN inkcre.blocks b ON b.id=c.to_ AND b.resolver='core.image.v1'
            WHERE r.from_=\(result.rootBlockID)
            """)
        let (storage, pointer) = try #require(
            try await rows.decode((Int32, String).self).first { _ in true })
        #expect(members.contains(storage))
        if storage == webDAV {
            #expect(UUID(uuidString: pointer)?.uuidString.lowercased() == pointer)
            var request = URLRequest(
                url: try #require(URL(string: endpoint)).appendingPathComponent(pointer))
            let auth = Data("\(user):\(webDAVPassword)".utf8).base64EncodedString()
            request.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
            let (downloaded, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(downloaded == imageData)
        } else {
            let objects = try await pg.query(
                "SELECT data FROM inkcre.storage_blobs WHERE id=(\(pointer)::jsonb->>'blob_id')::uuid"
            )
            let downloaded = try await objects.decode(Data.self).first { _ in true }
            #expect(downloaded == imageData)
        }
    }

    for unavailable in [invalidPool, Int32.max] {
        let rejected = CaptureRecord(payload: CapturePayload(materials: [image]))
        _ = try await store.freeze(rejected, target: target, imageStorageID: unavailable)
        try await queue.process(force: true)
        let retained = try #require(try await reopened.record(rejected.id))
        #expect(
            retained.state == .needsAction && retained.payload?.materials.first?.data == imageData)
        #expect(try await writer.recover(retained, secret: password) == nil)
    }
    await db.shutdown()
}

private func makeStorageTestPNG() throws -> Data {
    let side = 1024
    var pixels = Data(count: side * side * 4)
    let status = pixels.withUnsafeMutableBytes { buffer in
        SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
    }
    try #require(status == errSecSuccess)
    let provider = try #require(CGDataProvider(data: pixels as CFData))
    let image = try #require(
        CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let png = NSMutableData()
    let output = try #require(
        CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(output, image, nil)
    try #require(CGImageDestinationFinalize(output))
    try #require(png.length > 2 * 1024 * 1024)
    return png as Data
}
