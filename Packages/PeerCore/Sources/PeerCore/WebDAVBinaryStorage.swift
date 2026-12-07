import Foundation
import PostgresNIO

/// Reads and writes storage-relative UUID objects using the shared WebDAV storage configuration.
public struct WebDAVBinaryStorage: Sendable {
    public struct Option: Sendable, Identifiable {
        public let id: Int
        public let nickname: String
    }

    private struct Configuration: Decodable, Sendable {
        let endpoint: String
        let username: String
        let password: String
        let timeout: Int?
        let maxBytes: Int?

        enum CodingKeys: String, CodingKey {
            case endpoint, username, password, timeout
            case maxBytes = "max_bytes"
        }

        var url: URL? {
            guard endpoint == endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                !endpoint.contains(where: { "?#\\\r\n\t".contains($0) }),
                let url = URLComponents(string: endpoint),
                ["https", "http"].contains(url.scheme?.lowercased()), let host = url.host,
                !host.isEmpty, url.user == nil, url.password == nil,
                !username.isEmpty, !username.contains(":"), !password.isEmpty,
                (timeout ?? 30) > 0, (maxBytes ?? 1) > 0
            else { return nil }
            return url.url
        }
    }

    private struct Record: Sendable {
        let id: Int
        let type: String
        let config: Data
        let writable: Bool

        static func lookup(_ ids: [Int], on connection: PostgresConnection) async throws -> [Self] {
            let rows = try await connection.query(
                """
                SELECT s.id,s.type,s.config::text,t.writable FROM inkcre.storages s
                JOIN inkcre.storage_types t ON t.id=s.type WHERE s.id=ANY(\(ids))
                """, logger: PeerDatabase.logger)
            var records: [Self] = []
            for try await (id, type, config, writable) in rows.decode(
                (Int, String, String, Bool).self)
            {
                records.append(
                    .init(id: id, type: type, config: Data(config.utf8), writable: writable))
            }
            return records
        }
    }

    private struct Pool: Decodable {
        let storageIDs: [Int]
        enum CodingKeys: String, CodingKey { case storageIDs = "storage_ids" }
    }

    public let id: Int
    public var maximumBytes: Int { configuration.maxBytes ?? 64 * 1_024 * 1_024 }
    private let endpoint: URL
    private let configuration: Configuration

    public static func options(on connection: PostgresConnection) async throws -> [Option] {
        let rows = try await connection.query(
            """
            SELECT s.id,COALESCE(NULLIF(s.nickname,''),s.type) FROM inkcre.storages s
            JOIN inkcre.storage_types t ON t.id=s.type
            WHERE t.writable AND s.type IN ('webdav','writable_pool') ORDER BY s.nickname,s.id
            """, logger: PeerDatabase.logger)
        var options: [Option] = []
        for try await (id, nickname) in rows.decode((Int, String).self) {
            options.append(Option(id: id, nickname: nickname))
        }
        return options
    }

    public static func resolveWriteTarget(
        _ id: Int, on connection: PostgresConnection
    ) async throws -> [Self] {
        guard let selected = try await Record.lookup([id], on: connection).first, selected.writable
        else { throw PeerError.needsAction("存储 #\(id) 不可写入。") }
        guard selected.type == "writable_pool" else {
            return [try Self(record: selected)]
        }
        guard let pool = try? JSONDecoder().decode(Pool.self, from: selected.config),
            !pool.storageIDs.isEmpty, Set(pool.storageIDs).count == pool.storageIDs.count
        else { throw PeerError.needsAction("存储池 #\(id) 的成员配置无效。") }
        let records = try await Record.lookup(pool.storageIDs, on: connection)
        let byID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        return try pool.storageIDs.map { member in
            guard let record = byID[member], record.writable,
                let storage = try? Self(record: record)
            else {
                throw PeerError.needsAction("存储池 #\(id) 的成员 #\(member) 需要配置为可写的 WebDAV 存储。")
            }
            return storage
        }
    }

    public static func resolve(_ id: Int, on connection: PostgresConnection) async throws -> Self {
        guard let record = try await Record.lookup([id], on: connection).first else {
            throw PeerError.needsAction("找不到归档所在的存储 #\(id)。")
        }
        return try Self(record: record)
    }

    private init(record: Record) throws {
        guard record.type == "webdav",
            let configuration = try? JSONDecoder().decode(Configuration.self, from: record.config),
            let endpoint = configuration.url
        else { throw PeerError.needsAction("存储 #\(record.id) 的 WebDAV 配置不可用。") }
        self.id = record.id
        self.endpoint = endpoint
        self.configuration = configuration
    }

    /// Uploads one file without loading its contents into a Data value.
    public func put(file: URL) async throws -> UUID {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let byteCount = values.fileSize else {
            throw PeerError.needsAction("无法读取待归档文件。")
        }
        guard byteCount <= maximumBytes else {
            throw PeerError.needsAction("文件超过存储 #\(id) 的大小限制（\(maximumBytes) 字节）。")
        }
        let pointer = UUID()
        var request = request("PUT", pointer)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("*", forHTTPHeaderField: "If-None-Match")
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        do {
            let (_, response) = try await session.upload(for: request, fromFile: file)
            try validate(response, expected: nil)
            return pointer
        } catch is URLError {
            if Task.isCancelled { throw CancellationError() }
            throw PeerError.connection("无法上传到 WebDAV 存储 #\(id)。请检查网络连接和存储超时设置。")
        }
    }

    public func download(_ pointer: UUID) async throws -> URL {
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        let (url, response): (URL, URLResponse)
        do {
            (url, response) = try await session.download(for: request("GET", pointer))
        } catch is URLError {
            if Task.isCancelled { throw CancellationError() }
            throw PeerError.connection("无法从 WebDAV 存储 #\(id) 下载归档。请检查网络连接和存储超时设置。")
        }
        do {
            try validate(response, expected: 200)
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Discards an uploaded object only when the caller knows it has no graph reference.
    public func discard(_ pointer: UUID) async {
        let session = session(timeout: min(configuration.timeout ?? 30, 5))
        defer { session.finishTasksAndInvalidate() }
        _ = try? await session.data(for: request("DELETE", pointer))
    }

    private func request(_ method: String, _ pointer: UUID) -> URLRequest {
        var request = URLRequest(
            url: endpoint.appendingPathComponent(pointer.uuidString.lowercased()))
        request.httpMethod = method
        let auth = Data("\(configuration.username):\(configuration.password)".utf8)
            .base64EncodedString()
        request.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func session(timeout: Int? = nil) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        let seconds = Double(timeout ?? configuration.timeout ?? 30)
        config.timeoutIntervalForRequest = seconds
        config.timeoutIntervalForResource = seconds
        return URLSession(
            configuration: config, delegate: RejectWebDAVRedirects(), delegateQueue: nil)
    }

    private func validate(_ response: URLResponse, expected: Int?) throws {
        guard let response = response as? HTTPURLResponse else {
            throw PeerError.connection("WebDAV 存储 #\(id) 未返回 HTTP 响应。")
        }
        let code = response.statusCode
        guard expected.map({ $0 == code }) ?? ((200...299).contains(code) && code != 207) else {
            throw PeerError.needsAction("WebDAV 存储 #\(id) 返回 HTTP \(code)。")
        }
    }
}

private final class RejectWebDAVRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
