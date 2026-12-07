import Foundation
import PeerCore
import PostgresNIO

public protocol CaptureWriting: Sendable {
    /// Prepare authentication before the queue records a possible dispatch.
    func prepare(_ record: CaptureRecord, credentials: DatabaseCredentials) async throws
    func reserveBlockIDs(_ record: CaptureRecord, credentials: DatabaseCredentials) async throws
        -> BlockIDReservation
    func recover(_ record: CaptureRecord, credentials: DatabaseCredentials) async throws
        -> CaptureResult?
    func submit(_ record: CaptureRecord, credentials: DatabaseCredentials) async throws
        -> CaptureResult
}

public struct CaptureWriter: CaptureWriting {
    public static let descriptor: NativeExtensionDescriptor = {
        let bundle: Bundle
        if Bundle.main.bundleURL.pathExtension == "app" {
            guard
                let url = Bundle.main.url(
                    forResource: "InKCreCapture_Capture", withExtension: "bundle"),
                let packaged = Bundle(url: url)
            else {
                preconditionFailure("Missing packaged Capture distribution")
            }
            bundle = packaged
        } else {
            bundle = .module
        }
        guard let url = bundle.url(forResource: "extension", withExtension: "json"),
            let data = try? Data(contentsOf: url),
            let descriptor = try? JSONDecoder().decode(NativeExtensionDescriptor.self, from: data)
        else {
            preconditionFailure("Invalid bundled Capture manifest")
        }
        return descriptor
    }()
    private let database: PeerDatabase
    public init(database: PeerDatabase) { self.database = database }

    public func prepare(_ record: CaptureRecord, credentials: DatabaseCredentials) async throws {
        guard let target = record.target else { throw PeerError.invalid("待办缺少目标。") }
        _ = try await database.client(for: target, credentials: credentials)
    }

    public func reserveBlockIDs(_ record: CaptureRecord, credentials: DatabaseCredentials)
        async throws
        -> BlockIDReservation
    {
        guard let target = record.target, let payload = record.payload,
            let direct = record.directGraphV1, direct.reservation == nil
        else { throw PeerError.invalid("待办尚未冻结为可预留资料标识的提交。") }
        let count = CaptureGraph(materials: payload).blocks.count
        do {
            return try await database.withConnection(for: target, credentials: credentials) {
                connection in
                // Finish the sequence operation before SQLite can durably record its IDs.
                try await connection.withTransaction(logger: PeerDatabase.logger) {
                    try await InfoBase.reserveBlockIDs(count, on: $0)
                }
            }
        } catch { throw PeerDatabase.failure(error, dispatched: false) }
    }

    public func recover(_ record: CaptureRecord, secret: String) async throws -> CaptureResult? {
        try await recover(record, credentials: .password(secret))
    }

    public func recover(_ record: CaptureRecord, credentials: DatabaseCredentials) async throws
        -> CaptureResult?
    {
        guard let target = record.target, let payload = record.payload else {
            throw PeerError.invalid("待办缺少材料或目标。")
        }
        let lookup = try ResultLookup(record, payload: payload)
        do {
            return try await database.withConnection(for: target, credentials: credentials) {
                try await lookup.find(record.id, on: $0)
            }
        } catch { throw PeerDatabase.failure(error, dispatched: false) }
    }

    private enum ResultLookup: Sendable {
        case legacy(digest: String)
        case direct(BlockIDReservation?, materialCount: Int)

        init(_ record: CaptureRecord, payload: CapturePayload) throws {
            if let direct = record.directGraphV1 {
                self = .direct(
                    direct.reservation, materialCount: CaptureGraph.materialCount(for: payload))
            } else {
                self = .legacy(digest: try payload.canonicalDigest())
            }
        }

        func find(_ id: UUID, on connection: PostgresConnection) async throws -> CaptureResult? {
            switch self {
            case .legacy(let digest):
                let rows = try await connection.query(
                    """
                    SELECT content::jsonb->>'payload_digest',id,created_at FROM inkcre.blocks
                    WHERE CASE WHEN resolver='extensions.capture.capture.v1'
                      THEN content::jsonb->>'submission_id' END=\(id.uuidString.lowercased())
                    """, logger: PeerDatabase.logger)
                for try await (saved, root, date) in rows.decode((String, Int, Date).self) {
                    guard saved == digest else {
                        throw PeerError.needsAction("提交身份与已保存材料冲突，原材料已保留。")
                    }
                    return CaptureResult(submissionID: id, rootBlockID: root, committedAt: date)
                }
                return nil
            case .direct(let reservation, let materialCount):
                guard let reservation,
                    let date = try await InfoBase.committedBlockDate(
                        for: reservation, on: connection)
                else { return nil }
                // A surviving block proves the atomic write even if the library changed afterward.
                return CaptureResult(
                    submissionID: id, blockIDs: Array(reservation.ids.prefix(materialCount)),
                    committedAt: date)
            }
        }
    }

    public func submit(_ record: CaptureRecord, secret: String) async throws -> CaptureResult {
        try await submit(record, credentials: .password(secret))
    }

    public func submit(_ record: CaptureRecord, credentials: DatabaseCredentials) async throws
        -> CaptureResult
    {
        guard let target = record.target, let payload = record.payload else {
            throw PeerError.invalid("待办缺少冻结材料或目标。")
        }
        let graph: CaptureGraph
        let reservedIDs: [Int: Int]?
        let lookup: ResultLookup
        if let direct = record.directGraphV1 {
            try payload.validate()
            graph = CaptureGraph(materials: payload)
            guard let reservation = direct.reservation, reservation.ids.count == graph.blocks.count,
                Set(reservation.ids).count == reservation.ids.count,
                reservation.ids.allSatisfy({ $0 > 0 })
            else { throw PeerError.invalid("待办尚未保存完整的预留资料标识。") }
            reservedIDs = Dictionary(
                uniqueKeysWithValues: zip(graph.blocks.map(\.id), reservation.ids))
            lookup = try ResultLookup(record, payload: payload)
        } else {
            let legacy = try LegacyCaptureCommit(payload)
            graph = legacy.graph
            reservedIDs = nil
            lookup = .legacy(digest: legacy.payload_digest)
        }
        do {
            try await database.register(target, credentials: credentials)
            try await database.join(target, credentials: credentials, extension: Self.descriptor)
            let staged: StagedBinaryBlobs?
            if let storageID = record.imageStorageID, !graph.blobs.isEmpty {
                let plan = try await database.withConnection(for: target, credentials: credentials)
                {
                    connection -> Preparation in
                    if let existing = try await lookup.find(record.id, on: connection) {
                        return .existing(existing)
                    }
                    return .new(try await BinaryStorageTarget.resolve(storageID, on: connection))
                }
                switch plan {
                case .existing(let existing): return existing
                case .new(let storage): staged = try await storage.stage(graph.blobs)
                }
            } else {
                staged = nil
            }
            do {
                let (result, wroteGraph) = try await persist(
                    graph, lookup: lookup, reservedIDs: reservedIDs, submissionID: record.id,
                    target: target, credentials: credentials, staged: staged)
                if !wroteGraph { await staged?.discardExternalObjects() }
                return result
            } catch {
                // An uncertain COMMIT can already hold references to these objects.
                if let transaction = error as? PostgresTransactionError,
                    transaction.closureError != nil, transaction.rollbackError == nil,
                    transaction.commitError == nil
                {
                    await staged?.discardExternalObjects()
                }
                throw error
            }
        } catch {
            if PeerDatabase.isCancellation(error) { throw error }
            throw PeerDatabase.failure(error, dispatched: true)
        }
    }

    private enum Preparation: Sendable {
        case existing(CaptureResult)
        case new(BinaryStorageTarget)
    }

    private func persist(
        _ graph: CaptureGraph, lookup: ResultLookup, reservedIDs: [Int: Int]?,
        submissionID: UUID, target: ConnectionTarget, credentials: DatabaseCredentials,
        staged: StagedBinaryBlobs?
    ) async throws -> (CaptureResult, Bool) {
        try await database.withConnection(for: target, credentials: credentials) { connection in
            try await connection.withTransaction(logger: PeerDatabase.logger) { connection in
                try await PeerDatabase.requireSelection(
                    Self.descriptor, peerID: target.peerID, on: connection)
                // Serialize retries of this submission before checking or writing its graph.
                try await connection.query(
                    "SELECT pg_advisory_xact_lock(hashtextextended(\(submissionID.uuidString.lowercased()),0))",
                    logger: PeerDatabase.logger)
                if let existing = try await lookup.find(submissionID, on: connection) {
                    return (existing, false)
                }
                _ = try await InfoBase.persist(
                    blocks: graph.blocks, relations: graph.relations, blobs: graph.blobs,
                    staged: staged, reservedIDs: reservedIDs, on: connection)
                guard let result = try await lookup.find(submissionID, on: connection) else {
                    throw PeerError.outcomeUnknown
                }
                return (result, true)
            }
        }
    }
}
