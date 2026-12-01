import Foundation
import PostgresNIO

extension PeerDatabase {
    /// First joining may create a selection; subsequent reconnects never recreate removed participation.
    public func join(
        _ target: ConnectionTarget, password: String,
        extension descriptor: NativeExtensionDescriptor
    ) async throws {
        try await join(target, credentials: .password(password), extension: descriptor)
    }

    public func join(
        _ target: ConnectionTarget, credentials: DatabaseCredentials,
        extension descriptor: NativeExtensionDescriptor
    ) async throws {
        let defaults = UserDefaults(suiteName: "dev.inkcre.native-participation")!
        let key = "\(target.peerID).\(descriptor.name)"
        let firstJoin = !defaults.bool(forKey: key)
        let issue: String? = try await withConnection(for: target, credentials: credentials) {
            connection in
            try await connection.withTransaction(logger: Self.logger) { connection in
                if firstJoin {
                    try await connection.query(
                        "INSERT INTO inkcre.extensions(name) VALUES (\(descriptor.name)) ON CONFLICT (name) DO NOTHING",
                        logger: Self.logger)
                    try await connection.query(
                        """
                        INSERT INTO inkcre.extension_peer_participations(name,peer_id,distribution,version,enabled)
                        VALUES (\(descriptor.name),\(target.peerID),\(descriptor.distribution),\(descriptor.version),true)
                        ON CONFLICT (name,peer_id) DO NOTHING
                        """, logger: Self.logger)
                }
                do {
                    try await Self.requireSelection(
                        descriptor, peerID: target.peerID, on: connection)
                    return nil
                } catch PeerError.needsAction(let message) { return message }
            }
        }
        defaults.set(true, forKey: key)
        if let issue { throw PeerError.needsAction(issue) }
    }

    public static func requireSelection(
        _ descriptor: NativeExtensionDescriptor, peerID: UUID, on connection: PostgresConnection
    ) async throws {
        let rows = try await connection.query(
            """
            SELECT distribution,version,enabled FROM inkcre.extension_peer_participations
            WHERE name=\(descriptor.name) AND peer_id=\(peerID) FOR SHARE
            """, logger: Self.logger)
        for try await (distribution, version, enabled) in rows.decode((String?, String, Bool).self)
        {
            guard distribution == descriptor.distribution, version == descriptor.version else {
                throw PeerError.needsAction("此 Peer 选择的扩展版本不在当前应用中，请在扩展设置中对该信息库启用本机版本。")
            }
            guard enabled else {
                throw PeerError.needsAction("信息库中的扩展参与已停用；本机材料保留，请在扩展设置中对该信息库启用本机版本后继续。")
            }
            return
        }
        throw PeerError.needsAction("此 Peer 的扩展参与已移除；不会在重连时自动重建。")
    }

    /// Explicitly select the version shipped in this app for one info-base.
    public func useBundledVersion(
        _ descriptor: NativeExtensionDescriptor, target: ConnectionTarget, password: String
    ) async throws {
        try await useBundledVersion(descriptor, target: target, credentials: .password(password))
    }

    public func useBundledVersion(
        _ descriptor: NativeExtensionDescriptor, target: ConnectionTarget,
        credentials: DatabaseCredentials
    ) async throws {
        try await register(target, credentials: credentials)
        try await withConnection(for: target, credentials: credentials) { connection in
            try await connection.withTransaction(logger: Self.logger) { connection in
                try await connection.query(
                    "INSERT INTO inkcre.extensions(name) VALUES (\(descriptor.name)) ON CONFLICT (name) DO NOTHING",
                    logger: Self.logger)
                try await connection.query(
                    """
                    INSERT INTO inkcre.extension_peer_participations AS participation(name,peer_id,distribution,version,enabled)
                    VALUES (\(descriptor.name),\(target.peerID),\(descriptor.distribution),\(descriptor.version),true)
                    ON CONFLICT (name,peer_id) DO UPDATE SET
                      distribution=EXCLUDED.distribution,version=EXCLUDED.version,enabled=true,
                      config_schema=CASE
                        WHEN (participation.distribution,participation.version)
                             IS NOT DISTINCT FROM (EXCLUDED.distribution,EXCLUDED.version)
                        THEN participation.config_schema
                        ELSE NULL
                      END
                    """, logger: Self.logger)
            }
        }
        let defaults = UserDefaults(suiteName: "dev.inkcre.native-participation")!
        defaults.set(true, forKey: "\(target.peerID).\(descriptor.name)")
    }
}
