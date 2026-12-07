import Foundation
import PostgresNIO

public struct BinaryStorageTarget: Sendable {
    public static let defaultID: Int32 = -4

    public struct Option: Sendable, Identifiable {
        public let id: Int32
        public let nickname: String
    }

    private struct Record {
        let id: Int32
        let type: String
        let config: Data
        let writable: Bool

        var unavailable: PeerError {
            .needsAction("存储 #\(id) 的类型或配置无法在此 Mac 上写入。请检查存储配置后重试。")
        }

        static func lookup(_ ids: [Int32], on connection: PostgresConnection) async throws -> [Self]
        {
            let rows = try await connection.query(
                """
                SELECT s.id,s.type,s.config::text,t.writable FROM inkcre.storages s
                JOIN inkcre.storage_types t ON t.id=s.type WHERE s.id=ANY(\(ids))
                """, logger: PeerDatabase.logger)
            var results: [Self] = []
            for try await (id, type, config, writable) in rows.decode(
                (Int32, String, String, Bool).self)
            {
                results.append(
                    Self(id: id, type: type, config: Data(config.utf8), writable: writable))
            }
            return results
        }
    }

    private struct Pool: Decodable {
        let storageIDs: [Int32]

        enum CodingKeys: String, CodingKey { case storageIDs = "storage_ids" }
    }

    private enum Destination: Sendable {
        case postgresql(Int32)
        case webDAV(Int32, WebDAVCollection)

        init(record: Record) throws {
            guard record.writable else { throw record.unavailable }
            switch record.type {
            case "postgresql_binary":
                self = .postgresql(record.id)
            case "webdav":
                guard
                    let collection = try? JSONDecoder().decode(
                        WebDAVCollection.self, from: record.config),
                    collection.isValid
                else { throw record.unavailable }
                self = .webDAV(record.id, collection)
            default:
                throw record.unavailable
            }
        }
    }

    private let members: [Destination]

    public static func options(on connection: PostgresConnection) async throws -> [Option] {
        let rows = try await connection.query(
            """
            SELECT s.id,COALESCE(NULLIF(s.nickname,''),s.type) FROM inkcre.storages s
            JOIN inkcre.storage_types t ON t.id=s.type
            WHERE t.writable AND t.id IN ('postgresql_binary','webdav','writable_pool')
              AND s.id<>\(defaultID) ORDER BY s.nickname,s.id
            """, logger: PeerDatabase.logger)
        var options: [Option] = []
        for try await (id, nickname) in rows.decode((Int32, String).self) {
            options.append(Option(id: id, nickname: nickname))
        }
        return options
    }

    public static func resolve(_ id: Int32, on connection: PostgresConnection) async throws -> Self
    {
        guard let record = try await Record.lookup([id], on: connection).first else {
            throw PeerError.needsAction("找不到写入存储 #\(id)。请恢复该存储后重试。")
        }
        guard record.type == "writable_pool" else {
            return Self(members: [try Destination(record: record)])
        }
        guard record.writable,
            let pool = try? JSONDecoder().decode(Pool.self, from: record.config),
            !pool.storageIDs.isEmpty, Set(pool.storageIDs).count == pool.storageIDs.count
        else { throw record.unavailable }
        let members = try await Record.lookup(pool.storageIDs, on: connection)
        let byID = Dictionary(uniqueKeysWithValues: members.map { ($0.id, $0) })
        return try Self(
            members: pool.storageIDs.map { memberID in
                guard let member = byID[memberID] else {
                    throw PeerError.needsAction("存储池 #\(id) 缺少成员 #\(memberID)。请修复存储池后重试。")
                }
                do {
                    return try Destination(record: member)
                } catch {
                    throw PeerError.needsAction(
                        "存储池 #\(id) 的成员 #\(memberID) 无法在此 Mac 上写入。请修复存储池后重试。")
                }
            })
    }

    /// Sends external objects before the graph transaction. PostgreSQL blobs remain transactional.
    public func stage(_ blobs: [Int: Data]) async throws -> StagedBinaryBlobs {
        var staged = StagedBinaryBlobs()
        do {
            for (block, bytes) in blobs {
                switch members.randomElement()! {
                case .postgresql(let id):
                    staged.postgresIDs[block] = id
                case .webDAV(let id, let collection):
                    let pointer = UUID().uuidString.lowercased()
                    do {
                        try await collection.put(pointer, bytes: bytes)
                    } catch let PeerError.needsAction(message) {
                        throw PeerError.needsAction("存储 #\(id) 写入失败。\(message)")
                    } catch {
                        if Task.isCancelled { throw CancellationError() }
                        throw PeerError.connection("暂时无法写入存储 #\(id)。请检查 WebDAV 连接后重试。")
                    }
                    staged.remote[block] = .init(id: id, pointer: pointer, collection: collection)
                }
            }
            return staged
        } catch {
            await staged.discardExternalObjects()
            throw error
        }
    }
}

public struct StagedBinaryBlobs: Sendable {
    struct RemoteObject: Sendable {
        let id: Int32
        let pointer: String
        fileprivate let collection: WebDAVCollection
    }

    fileprivate(set) var postgresIDs: [Int: Int32] = [:]
    fileprivate(set) var remote: [Int: RemoteObject] = [:]

    /// Clean up objects when this attempt's graph is known to have remained uncommitted.
    public func discardExternalObjects() async {
        let objects = remote.values
        guard !objects.isEmpty else { return }
        // Compensation can be needed after the upload task was cancelled.
        await Task.detached {
            await withTaskGroup(of: Void.self) { group in
                for object in objects {
                    group.addTask { await object.collection.discard(object.pointer) }
                }
            }
        }.value
    }
}

private struct WebDAVCollection: Decodable, Sendable {
    let endpoint: String
    let username: String
    let password: String
    let timeout: Int?
    let maxBytes: Int?

    enum CodingKeys: String, CodingKey {
        case endpoint, username, password, timeout
        case maxBytes = "max_bytes"
    }

    var isValid: Bool {
        guard endpoint == endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
            !endpoint.contains(where: { "?#\\\r\n\t".contains($0) }),
            let url = URLComponents(string: endpoint),
            ["https", "http"].contains(url.scheme?.lowercased()), let host = url.host,
            !host.isEmpty,
            url.user == nil, url.password == nil, !username.isEmpty, !password.isEmpty,
            !username.contains(":"), (timeout ?? 30) > 0, (maxBytes ?? 1) > 0
        else { return false }
        return true
    }

    func put(_ pointer: String, bytes: Data) async throws {
        guard bytes.count <= (maxBytes ?? 64 * 1024 * 1024) else {
            throw PeerError.needsAction("图片超过该存储的大小限制。")
        }
        let status = try await request(
            "PUT", pointer: pointer, bytes: bytes, seconds: timeout ?? 30)
        guard (200...299).contains(status), status != 207 else {
            if status == 408 || status == 429 || status >= 500 {
                throw URLError(.badServerResponse)
            }
            throw PeerError.needsAction("WebDAV 返回 HTTP \(status)。请检查集合地址和写入权限后重试。")
        }
    }

    func discard(_ pointer: String) async {
        _ = try? await request(
            "DELETE", pointer: pointer, bytes: nil, seconds: min(timeout ?? 30, 5))
    }

    private func request(_ method: String, pointer: String, bytes: Data?, seconds: Int)
        async throws -> Int
    {
        guard let url = URL(string: endpoint)?.appendingPathComponent(pointer) else {
            throw PeerError.needsAction("WebDAV 集合地址无效。")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let auth = Data("\(username):\(password)".utf8).base64EncodedString()
        request.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
        if bytes != nil {
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue("*", forHTTPHeaderField: "If-None-Match")
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Double(seconds)
        config.timeoutIntervalForResource = Double(seconds)
        let session = URLSession(
            configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let response: URLResponse
        if let bytes {
            (_, response) = try await session.upload(for: request, from: bytes)
        } else {
            (_, response) = try await session.data(for: request)
        }
        guard let response = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return response.statusCode
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
