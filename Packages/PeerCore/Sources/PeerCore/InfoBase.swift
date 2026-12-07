import Foundation
import PostgresNIO

public struct GraphBlock: Sendable, Encodable {
    public let id: Int
    public let resolver: String
    public let content: String
    public init(id: Int, resolver: String, content: String) {
        self.id = id
        self.resolver = resolver
        self.content = content
    }
}
// 数据库图协议直接使用 from_／to_ 字段。
// swift-format-ignore: AlwaysUseLowerCamelCase
public struct GraphRelation: Sendable, Encodable {
    public let from_: Int
    public let to_: Int
    public let content: String
    public init(from_: Int, to_: Int, content: String) {
        self.from_ = from_
        self.to_ = to_
        self.content = content
    }
}

public struct BlockIDReservation: Codable, Sendable, Equatable {
    public let ids: [Int]
    public let sequenceGeneration: Int

    public init(ids: [Int], sequenceGeneration: Int) {
        self.ids = ids
        self.sequenceGeneration = sequenceGeneration
    }
}

/// Uses the caller's transaction; storage pointers and byte mechanics belong to the Host.
public enum InfoBase {
    public static func createBlock(
        resolver: String, content: String, on connection: PostgresConnection
    ) async throws -> Int {
        let rows = try await connection.query(
            "INSERT INTO inkcre.blocks(resolver,content) VALUES (\(resolver),\(content)) RETURNING id",
            logger: PeerDatabase.logger)
        for try await id in rows.decode(Int.self) { return id }
        throw PeerError.connection("信息库未返回资料标识。")
    }

    public static func updateBlock(
        _ id: Int, content: String, resolver: String? = nil, on connection: PostgresConnection
    )
        async throws
    {
        let rows = try await connection.query(
            "UPDATE inkcre.blocks SET content=\(content),resolver=COALESCE(\(resolver),resolver) WHERE id=\(id) RETURNING id",
            logger: PeerDatabase.logger)
        for try await _ in rows.decode(Int.self) { return }
        throw PeerError.needsAction("资料已被移除。")
    }

    public static func relate(
        _ from: Int, to: Int, content: String, on connection: PostgresConnection
    ) async throws {
        try await connection.query(
            "INSERT INTO inkcre.relations(from_,to_,content) VALUES (\(from),\(to),\(content))",
            logger: PeerDatabase.logger)
    }

    public static func reserveBlockIDs(_ count: Int, on connection: PostgresConnection)
        async throws -> BlockIDReservation
    {
        let rows = try await connection.query(
            """
            SELECT nextval(pg_get_serial_sequence('inkcre.blocks', 'id'))
            FROM generate_series(1, \(count)::integer)
            """, logger: PeerDatabase.logger)
        var ids: [Int] = []
        for try await id in rows.decode(Int.self) { ids.append(id) }
        let generation = try await connection.query(
            "SELECT pg_relation_filenode(pg_get_serial_sequence('inkcre.blocks','id')::regclass)::bigint",
            logger: PeerDatabase.logger)
        for try await value in generation.decode(Int.self) {
            return BlockIDReservation(ids: ids, sequenceGeneration: value)
        }
        throw PeerError.connection("信息库未返回 Block 标识的分配代际。")
    }

    /// Looks up an atomic write by exclusive IDs in the same sequence generation.
    public static func committedBlockDate(
        for reservation: BlockIDReservation, on connection: PostgresConnection
    ) async throws -> Date? {
        // TRUNCATE ... RESTART IDENTITY locks blocks exclusively and gives its sequence a new filenode.
        let rows = try await connection.query(
            """
            SELECT pg_relation_filenode(pg_get_serial_sequence('inkcre.blocks','id')::regclass)::bigint,
              (SELECT created_at FROM inkcre.blocks WHERE id=ANY(\(reservation.ids)::integer[]) LIMIT 1)
            """, logger: PeerDatabase.logger)
        for try await (generation, date) in rows.decode((Int, Date?).self) {
            guard generation == reservation.sequenceGeneration else {
                throw PeerError.needsAction("原信息库的资料标识已重置，无法确认这次收入。原材料可导出后重新采集。")
            }
            return date
        }
        throw PeerError.outcomeUnknown
    }

    public static func persist(
        blocks: [GraphBlock], relations: [GraphRelation],
        blobs: [Int: Data], staged: StagedBinaryBlobs? = nil, reservedIDs: [Int: Int]? = nil,
        on connection: PostgresConnection
    ) async throws -> [Int: Int] {
        var ids: [Int: Int] = [:]
        for block in blocks {
            var content = block.content
            var storage: Int32? = nil
            if let remote = staged?.remote[block.id] {
                content = remote.pointer
                storage = remote.id
            } else if let bytes = blobs[block.id] {
                let blobID = UUID()
                try await connection.query(
                    "INSERT INTO inkcre.storage_blobs(id,data) VALUES (\(blobID),\(bytes))",
                    logger: PeerDatabase.logger)
                content = "{\"blob_id\":\"\(blobID.uuidString.lowercased())\"}"
                storage = staged?.postgresIDs[block.id] ?? BinaryStorageTarget.defaultID
            }
            if let reservedIDs {
                guard let id = reservedIDs[block.id] else {
                    throw PeerError.invalid("提交图缺少预留的 Block 标识。")
                }
                try await connection.query(
                    """
                    INSERT INTO inkcre.blocks(id,resolver,content,storage) VALUES (\(id),\(block.resolver),\(content),\(storage))
                    """, logger: PeerDatabase.logger)
                ids[block.id] = id
            } else {
                let rows = try await connection.query(
                    """
                    INSERT INTO inkcre.blocks(resolver,content,storage) VALUES (\(block.resolver),\(content),\(storage)) RETURNING id
                    """, logger: PeerDatabase.logger)
                for try await id in rows.decode(Int.self) { ids[block.id] = id }
            }
        }
        for relation in relations {
            guard let from = ids[relation.from_], let to = ids[relation.to_] else {
                throw PeerError.invalid("图关系引用了本次提交以外的 Block。")
            }
            try await connection.query(
                "INSERT INTO inkcre.relations(from_,to_,content) VALUES (\(from),\(to),\(relation.content))",
                logger: PeerDatabase.logger)
        }
        return ids
    }
}
