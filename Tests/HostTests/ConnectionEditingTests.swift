import Foundation
import PeerCore
import PeerMacUI
import Security
import Testing

@testable import InKCreApp

@MainActor
struct ConnectionEditingTests {
    @Test func detailsPreserveTheSessionUntilExplicitReauthorization() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("fixture.keychain").path
        let secret = UUID().uuidString
        var created: SecKeychain?
        let status = secret.withCString {
            SecKeychainCreate(path, UInt32(secret.utf8.count), $0, false, nil, &created)
        }
        try #require(status == errSecSuccess)
        let keychain = try #require(created)
        defer { #expect(SecKeychainDelete(keychain) == errSecSuccess) }
        let domain = "dev.inkcre.connections-test.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = CredentialStore(service: domain, keychain: keychain)
        let context = PeerHostContext(identity: domain, directory: directory, credentials: store)
        let host = PeerHost(context: context, defaults: defaults)
        let first = ConnectionTarget(host: "localhost", database: "unused", username: "peer")
        try await context.connections.save(first)
        try await host.reloadConnections()
        host.connectionIssue = "待重新认证"
        let original = try await context.database.authorize(first, password: "in-memory")
        func save(_ target: ConnectionTarget, password: String = "") async throws
            -> ConnectionTarget
        {
            try await context.saveEdited(
                host: target.host, port: String(target.port), database: target.database,
                username: target.username, tls: target.tls,
                web: target.webURL?.absoluteString ?? "",
                password: password, name: target.name, previous: host.connection)
        }

        var details = first
        details.name = "开发"
        details.webURL = URL(string: "https://example.test")
        let saved = try await save(details)
        host.updateConnectionDetails(saved)
        #expect(try await context.connections.load() == details)
        #expect(host.savedConnections == [details])
        #expect(host.connection == details)
        #expect(host.connectionIssue == "待重新认证")
        #expect(
            try await context.database.client(for: saved, credentials: .keychain(store))
                === original)

        // The disposable Keychain has no password. Only an explicit retry should revoke the pool.
        await host.reauthorizeConnection()
        #expect(host.connectionIssue?.contains("凭据") == true)
        await #expect(throws: PeerError.self) {
            try await context.database.client(for: saved, credentials: .keychain(store))
        }
        var differentRole = saved
        differentRole.username = "other"
        var differentTLS = saved
        differentTLS.tls = .disable
        var differentDatabase = saved
        differentDatabase.database = "other"
        for edited in [differentRole, differentTLS, differentDatabase] {
            await #expect(throws: PeerError.self) { try await save(edited) }
            #expect(try await context.connections.load() == saved)
        }
        _ = try await save(saved, password: "first-fixture")
        #expect(try store.read(for: first.id) == "first-fixture")
        let current = try await context.database.client(for: saved, credentials: .keychain(store))
        try store.save("second-fixture", for: first.id)
        try #require(SecKeychainLock(keychain) == errSecSuccess)
        details.webURL = nil
        host.updateConnectionDetails(try await save(details))
        #expect(
            try await context.database.client(for: details, credentials: .keychain(store))
                === current)
        #expect(try await context.connections.load() == details)
        let unlocked = secret.withCString {
            SecKeychainUnlock(keychain, UInt32(secret.utf8.count), $0, true)
        }
        try #require(unlocked == errSecSuccess)
        await host.reauthorizeConnection()
        #expect(host.connectionIssue == nil)
        #expect(
            try await context.database.client(for: details, credentials: .keychain(store))
                !== current)
        var replaced = details
        replaced.username = "replacement"
        try await context.connections.save(replaced)
        await #expect(throws: PeerError.self) { try await save(details) }
        #expect(try await context.connections.load() == replaced)
        await context.database.shutdown()
    }
}
