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
                    try await Self.saveBundledSelection(
                        descriptor, peerID: target.peerID, replaceExisting: false, on: connection)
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
            SELECT entry->>'distribution', entry->>'version', (entry->>'enabled')::boolean
            FROM inkcre.extensions AS extension
            CROSS JOIN LATERAL (SELECT installations -> \(peerID)::uuid::text AS entry) AS selected
            WHERE name=\(descriptor.name) AND entry IS NOT NULL
            FOR SHARE OF extension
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
                try await Self.saveBundledSelection(
                    descriptor, peerID: target.peerID, replaceExisting: true, on: connection)
            }
        }
        let defaults = UserDefaults(suiteName: "dev.inkcre.native-participation")!
        defaults.set(true, forKey: "\(target.peerID).\(descriptor.name)")
    }

    private static func saveBundledSelection(
        _ descriptor: NativeExtensionDescriptor, peerID: UUID, replaceExisting: Bool,
        on connection: PostgresConnection
    ) async throws {
        // Peer deletion takes the Peer lock before removing its entries from Extension rows.
        let peer = try await connection.query(
            "SELECT id FROM inkcre.peers WHERE id=\(peerID) FOR KEY SHARE", logger: Self.logger)
        for try await _ in peer {}
        try await connection.query(
            "INSERT INTO inkcre.extensions(name) VALUES (\(descriptor.name)) ON CONFLICT (name) DO NOTHING",
            logger: Self.logger)
        let rows = try await connection.query(
            """
            WITH selected AS (
                SELECT installations -> \(peerID)::uuid::text AS entry
                FROM inkcre.extensions WHERE name=\(descriptor.name) FOR UPDATE
            )
            SELECT inkcre.patch_extension_installation(
                \(descriptor.name), \(peerID), jsonb_build_object(
                    'distribution', \(descriptor.distribution)::text,
                    'version', \(descriptor.version)::text, 'enabled', true,
                    'config_schema', CASE
                        WHEN entry->>'distribution'=\(descriptor.distribution)
                         AND entry->>'version'=\(descriptor.version) THEN entry->'config_schema'
                    END,
                    'source_repository', NULL::text
                ),
                CASE WHEN \(replaceExisting) AND entry IS NOT NULL THEN '{}'::jsonb END
            ) IS NOT NULL FROM selected
            """, logger: Self.logger)
        for try await updated in rows.decode(Bool.self) {
            if updated || !replaceExisting { return }
        }
        throw PeerError.needsAction("所选扩展已发生变化，请重新启用本机版本。")
    }
}
