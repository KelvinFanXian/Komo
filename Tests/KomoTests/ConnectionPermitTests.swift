import Foundation
import XCTest
@testable import Komo

final class ConnectionPermitTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    func testDatabaseOperationsMatchPurposeWithoutBatchAndPreserveLegacyGrants() throws {
        for operation in [PermitOperation.read, .write, .ddl] {
            let (fixtureRegistry, connection) = fixture(operation: operation,
                                                        batch: operation == .read ? "" : "legacy-batch")
            let encoded = try JSONEncoder().encode(fixtureRegistry)
            var registry = try JSONDecoder().decode(PermitRegistry.self, from: encoded)
            XCTAssertTrue(registry.isValid)
            var request = registry.grants[0].request(for: connection.alias)
            XCTAssertNil(request.batch)
            XCTAssertEqual(registry.decision(for: request, at: now) { $0 == connection.credentialID }, .allowed)
            XCTAssertEqual(registry.decision(for: request, at: now) { _ in false }, .missingCredential)
            XCTAssertEqual(registry.decision(for: request, at: registry.grants[0].expiresAt) { _ in true }, .noGrant)

            if operation != .read {
                request.batch = "legacy-batch"
                XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .allowed)
                request.batch = nil
            }
            let wrongPurpose = PermitRequest(connection: connection.alias, operation: operation, purpose: "Fixture")
            XCTAssertEqual(registry.decision(for: wrongPurpose, at: now) { _ in true }, .noGrant)
            let wrongOperation: PermitOperation = operation == .read ? .write : .read
            let wrongCapability = PermitRequest(connection: connection.alias, operation: wrongOperation, purpose: "fixture")
            XCTAssertEqual(registry.decision(for: wrongCapability, at: now) { _ in true }, .noGrant)

            registry.connections[0].paused = true
            XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .paused)
            registry.connections[0].paused = false
            XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .allowed)
            XCTAssertTrue(registry.revoke([registry.grants[0].id], for: connection, at: now))
            XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .noGrant)
        }
    }

    func testDeniesExpiredRevokedPausedAndChangedTargets() {
        let (fixtureRegistry, connection) = fixture(operation: .read)
        var registry = fixtureRegistry
        let request = PermitRequest(connection: connection.alias, operation: .read, purpose: "fixture")
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .allowed)
        XCTAssertEqual(registry.decision(for: request, at: registry.grants[0].expiresAt) { _ in true }, .noGrant)
        XCTAssertEqual(registry.decision(for: request, at: now.addingTimeInterval(-90)) { _ in true }, .noGrant)

        registry.connections[0].paused = true
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .paused)
        registry.connections[0].paused = false

        registry.grants[0].revokedAt = now
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .noGrant)
        registry.grants[0].revokedAt = nil

        registry.connections[0].targetRevision = UUID()
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .noGrant)
    }

    func testAPIMatchesMethodAndPathExactly() {
        let (registry, connection) = fixture(operation: .get, route: "/sample", batch: "api-fixture")
        var request = PermitRequest(connection: connection.alias, operation: .get, route: "/sample",
                                    purpose: "fixture", batch: "api-fixture")
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .allowed)
        request.batch = nil
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .noGrant)
        request.batch = "api-fixture"
        request.route = "/sample/other"
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .noGrant)
        request.route = "/sample?other=1"
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .invalidRequest)
        let database = PermitRequest(connection: connection.alias, operation: .read, purpose: "fixture")
        XCTAssertEqual(registry.decision(for: database, at: now) { _ in true }, .wrongOperation)
    }

    func testServiceReloadsPrivateStateAndFailsClosed() throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let file = PermitFile(directory: temporary.appending(path: "permits"))
        defer { try? FileManager.default.removeItem(at: temporary) }
        let (fixtureRegistry, connection) = fixture(operation: .read)
        var registry = fixtureRegistry
        let request = Data("""
            {"connection":"example","operation":"read","purpose":"fixture"}
            """.utf8)
        let credentialExists: (UUID) -> Bool = { $0 == connection.credentialID }

        XCTAssertEqual(PermitService.evaluate(request, file: file, now: now, credentialExists: credentialExists),
                       .unknownConnection)
        registry = try file.save(registry)
        XCTAssertEqual(PermitService.evaluate(request, file: file, now: now, credentialExists: credentialExists),
                       .allowed)
        let staleRegistry = registry
        registry.grants[0].revokedAt = now
        registry = try file.save(registry)
        XCTAssertThrowsError(try file.save(staleRegistry)) { error in
            guard case PermitStorageError.staleEdit = error else { return XCTFail("Expected stale edit error") }
        }
        XCTAssertEqual(PermitService.evaluate(request, file: file, now: now, credentialExists: credentialExists),
                       .noGrant)

        let record = file.directory.appending(path: "registry.json")
        let modes = try FileManager.default.attributesOfItem(atPath: record.path)
        XCTAssertEqual(modes[.posixPermissions] as? Int, 0o600)
        let directoryModes = try FileManager.default.attributesOfItem(atPath: file.directory.path)
        XCTAssertEqual(directoryModes[.posixPermissions] as? Int, 0o700)
        try Data("invalid".utf8).write(to: record)
        XCTAssertEqual(PermitService.evaluate(request, file: file, now: now, credentialExists: credentialExists),
                       .localStateUnavailable)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: record.path)
        XCTAssertThrowsError(try file.save(registry))
        XCTAssertEqual(PermitService.evaluate(request, file: file, now: now, credentialExists: credentialExists),
                       .localStateUnavailable)
    }

    func testConnectionRejectsEmbeddedCredentials() {
        var target = ConnectionTarget(kind: .api, address: "https://example.invalid",
                                      resource: "sample", account: "example")
        XCTAssertTrue(target.isComplete)
        target.address = "https://example:fixture@example.invalid"
        XCTAssertFalse(target.isComplete)
        target.address = "https://example.invalid?token=fixture"
        XCTAssertFalse(target.isComplete)
        target.kind = .postgresql
        target.address = "example.invalid:5432"
        XCTAssertTrue(target.isComplete)
        target.address = "postgresql://example:fixture@example.invalid/sample"
        XCTAssertFalse(target.isComplete)
    }

    func testImportsIncompleteRecordWithoutGrantingExecution() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PermitFile(directory: directory)
        var connection = PermitConnection(alias: "example", target: ConnectionTarget(kind: .api, environment: "sample"))
        let history = ImportedAuthorization(title: "Example", fields: [.init(label: "授权期限", value: "原批次")])
        XCTAssertTrue(connection.isValid)
        connection.importedAuthorization = history
        XCTAssertTrue(connection.isValid)
        connection.credentialID = UUID()
        XCTAssertFalse(connection.isValid)
        connection.credentialID = nil

        var registry = PermitRegistry()
        registry.connections = [connection]
        _ = try file.save(registry)
        registry = try file.load()
        XCTAssertEqual(registry.connections.first?.importedAuthorization, history)

        let request = PermitRequest(connection: "example", operation: .get, route: "/sample", purpose: "fixture")
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .incompleteTarget)

        registry.connections[0].target.address = "https://example.invalid"
        registry.connections[0].target.resource = "sample"
        registry.connections[0].target.account = "example"
        registry.connections[0].credentialID = UUID()
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .noGrant)
    }

    func testPauseScopesComposeAndResumingKeepsExistingGrants() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PermitFile(directory: directory)
        let (dbRegistry, database) = fixture(operation: .read)
        let (apiRegistry, apiFixture) = fixture(operation: .get, route: "/sample")
        var api = apiFixture
        api.alias = "sample-api"
        var registry = dbRegistry
        registry.connections.append(api)
        registry.grants.append(contentsOf: apiRegistry.grants)
        let read = PermitRequest(connection: database.alias, operation: .read, purpose: "fixture")
        let get = PermitRequest(connection: api.alias, operation: .get, route: "/sample", purpose: "fixture")

        func verify(_ databaseDecision: PermitDecision, _ apiDecision: PermitDecision) {
            XCTAssertEqual(registry.decision(for: read, at: now) { _ in true }, databaseDecision)
            XCTAssertEqual(registry.decision(for: get, at: now) { _ in true }, apiDecision)
        }
        verify(.allowed, .allowed)

        registry.setPaused(true, for: .database)
        verify(.paused, .allowed)
        registry.connections[1].paused = true
        registry.setAllPaused(true)
        registry = try file.save(registry)
        registry = try file.load()
        verify(.paused, .paused)
        XCTAssertEqual(registry.pauseScope(for: registry.connections[0]), .all)

        registry.setAllPaused(false)
        verify(.paused, .paused)
        XCTAssertEqual(registry.pauseScope(for: registry.connections[0]), .group)
        XCTAssertEqual(registry.pauseScope(for: registry.connections[1]), .connection)
        registry.setPaused(false, for: .database)
        verify(.allowed, .paused)
        registry.connections[1].paused = false
        verify(.allowed, .allowed)
        XCTAssertEqual(registry.decision(for: read, at: now.addingTimeInterval(120)) { _ in true }, .noGrant)
    }

    func testRevokingSelectedGrantsPreservesOtherConnectionsAndPreviousRevocation() {
        let (fixtureRegistry, database) = fixture(operation: .read)
        let (otherRegistry, other) = fixture(operation: .read)
        var registry = fixtureRegistry
        let first = registry.grants[0]
        let second = PermitGrant(connectionID: database.id, targetRevision: database.targetRevision, operation: .read,
                                 purpose: "second", source: "test", expiresAt: first.expiresAt, grantedAt: first.grantedAt)
        registry.grants += [second, otherRegistry.grants[0]]

        XCTAssertTrue(registry.revoke([first.id], for: database, at: now))
        XCTAssertEqual(registry.grants[0].revokedAt, now)
        XCTAssertNil(registry.grants[1].revokedAt)
        XCTAssertTrue(registry.revoke(Set(registry.grants.map(\.id)), for: database, at: now.addingTimeInterval(1)))
        XCTAssertEqual(registry.grants[0].revokedAt, now)
        XCTAssertNotNil(registry.grants[1].revokedAt)
        XCTAssertNil(registry.grants.first { $0.connectionID == other.id }?.revokedAt)
        XCTAssertFalse(registry.revoke([second.id], for: database, at: now))
    }

    func testLoadsLegacyRegistryAndPersistsNewPauseState() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        let file = PermitFile(directory: directory)
        let (fixtureRegistry, connection) = fixture(operation: .read)
        let encoded = try JSONEncoder().encode(fixtureRegistry)
        var versionOne = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        versionOne["version"] = 1
        XCTAssertTrue(manager.createFile(atPath: directory.appending(path: "registry.json").path,
                                         contents: try JSONSerialization.data(withJSONObject: versionOne),
                                         attributes: [.posixPermissions: 0o600]))

        try file.prepare()
        var registry = try file.load()
        XCTAssertNil(registry.pauseScope(for: connection))
        registry.setAllPaused(true)
        _ = try file.save(registry)
        registry = try file.load()
        XCTAssertEqual(registry.version, 3)
        XCTAssertEqual(registry.pauseScope(for: connection), .all)
        XCTAssertEqual(registry.grants.map(\.id), fixtureRegistry.grants.map(\.id))
    }

    func testAdjustingGrantReplacesItsScopeAndRejectsAStaleEdit() throws {
        let (fixtureRegistry, connection) = fixture(operation: .read)
        var registry = fixtureRegistry
        let original = try XCTUnwrap(registry.grants.first)
        let read = PermitRequest(connection: connection.alias, operation: .read, purpose: original.purpose)
        let write = PermitRequest(connection: connection.alias, operation: .write, purpose: "corrected")
        var replacement = PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
                                      operation: .write, purpose: "", source: "test",
                                      expiresAt: now.addingTimeInterval(300), grantedAt: now)

        XCTAssertFalse(registry.applyGrant(replacement, replacing: original.id, at: now))
        XCTAssertNil(registry.grants.first?.revokedAt)
        XCTAssertEqual(registry.decision(for: read, at: now) { _ in true }, .allowed)

        replacement.purpose = write.purpose
        XCTAssertTrue(registry.applyGrant(replacement, replacing: original.id, at: now))
        XCTAssertEqual(registry.grants.first?.revokedAt, now)
        XCTAssertEqual(registry.decision(for: read, at: now) { _ in true }, .noGrant)
        XCTAssertEqual(registry.decision(for: write, at: now) { _ in true }, .allowed)

        replacement.id = UUID()
        XCTAssertFalse(registry.applyGrant(replacement, replacing: original.id, at: now))
        XCTAssertEqual(registry.grants.count, 2)
    }

    func testUncheckingDatabaseCapabilityPreservesOtherCapabilitiesAndExpiry() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PermitFile(directory: directory)
        let (fixtureRegistry, connection) = fixture(operation: .read)
        var registry = fixtureRegistry
        let write = PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
                                operation: .write, purpose: "write", source: "test",
                                expiresAt: now.addingTimeInterval(300), grantedAt: now)
        let readRequest = PermitRequest(connection: connection.alias, operation: .read, purpose: "fixture")
        let writeRequest = PermitRequest(connection: connection.alias, operation: .write,
                                         purpose: write.purpose)

        XCTAssertTrue(registry.applyGrant(write, replacing: nil, at: now))
        registry.connections[0].setEnabled(false, for: write.capability)
        _ = try file.save(registry)
        registry = try file.load()
        XCTAssertEqual(registry.decision(for: readRequest, at: now) { _ in true }, .allowed)
        XCTAssertEqual(registry.decision(for: writeRequest, at: now) { _ in true }, .disabledCapability)

        registry.connections[0].setEnabled(true, for: write.capability)
        XCTAssertEqual(registry.decision(for: writeRequest, at: now) { _ in true }, .allowed)
        XCTAssertEqual(registry.decision(for: writeRequest, at: write.expiresAt) { _ in true }, .noGrant)
        XCTAssertEqual(registry.grants.first(where: { $0.id == write.id })?.expiresAt, write.expiresAt)
    }

    func testAPICapabilityCheckboxScopesToMethodAndPath() {
        let (fixtureRegistry, connection) = fixture(operation: .get, route: "/one")
        var registry = fixtureRegistry
        let second = PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
                                 operation: .get, route: "/two", purpose: "fixture", source: "test",
                                 expiresAt: now.addingTimeInterval(300), grantedAt: now)
        let firstRequest = PermitRequest(connection: connection.alias, operation: .get, route: "/one", purpose: "fixture")
        let secondRequest = PermitRequest(connection: connection.alias, operation: .get, route: "/two", purpose: "fixture")
        XCTAssertTrue(registry.applyGrant(second, replacing: nil, at: now))
        registry.connections[0].setEnabled(false, for: PermitCapability(operation: .get, route: "/one"))
        XCTAssertEqual(registry.decision(for: firstRequest, at: now) { _ in true }, .disabledCapability)
        XCTAssertEqual(registry.decision(for: secondRequest, at: now) { _ in true }, .allowed)

        let revised = PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
                                  operation: .get, route: "/one", purpose: "corrected", source: "test",
                                  expiresAt: now.addingTimeInterval(300), grantedAt: now)
        XCTAssertTrue(registry.applyGrant(revised, replacing: registry.grants[0].id, at: now))
        let revisedRequest = PermitRequest(connection: connection.alias, operation: .get, route: "/one", purpose: "corrected")
        XCTAssertEqual(registry.decision(for: revisedRequest, at: now) { _ in true }, .disabledCapability)
    }

    func testAuthorizingDisabledCapabilityDoesNotRestoreOlderScope() throws {
        let (fixtureRegistry, connection) = fixture(operation: .read)
        var registry = fixtureRegistry
        let original = try XCTUnwrap(registry.grants.first)
        let authorization = PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
                                        operation: .read, purpose: "new-purpose", source: "test",
                                        expiresAt: now.addingTimeInterval(300), grantedAt: now)
        let oldRequest = PermitRequest(connection: connection.alias, operation: .read, purpose: original.purpose)
        let newRequest = PermitRequest(connection: connection.alias, operation: .read, purpose: authorization.purpose)
        registry.connections[0].setEnabled(false, for: original.capability)
        XCTAssertEqual(registry.decision(for: oldRequest, at: now) { _ in true }, .disabledCapability)

        XCTAssertTrue(registry.applyGrant(authorization, replacing: nil, at: now, enablingCapability: true))
        XCTAssertEqual(registry.grants.first?.revokedAt, now)
        XCTAssertEqual(registry.decision(for: oldRequest, at: now) { _ in true }, .noGrant)
        XCTAssertEqual(registry.decision(for: newRequest, at: now) { _ in true }, .allowed)
    }

    func testDisplayNamePersistsWithoutChangingConnectionIdentityOrGrant() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PermitFile(directory: directory)
        let (fixtureRegistry, connection) = fixture(operation: .read)
        var registry = fixtureRegistry
        XCTAssertEqual(connection.displayTitle, connection.alias)
        registry.connections[0].importedAuthorization = ImportedAuthorization(title: "原名称", fields: [])
        XCTAssertEqual(registry.connections[0].displayTitle, "原名称")
        registry.connections[0].displayName = "  测试库  "
        _ = try file.save(registry)
        let updated = try file.load()
        XCTAssertEqual(updated.connections[0].displayTitle, "测试库")
        XCTAssertEqual(updated.connections[0].alias, connection.alias)
        XCTAssertEqual(updated.connections[0].targetRevision, connection.targetRevision)
        let request = try XCTUnwrap(updated.grants.first).request(for: connection.alias)
        XCTAssertEqual(updated.decision(for: request, at: now) { _ in true }, .allowed)
    }

    func testCardOrderPersistsAndOnlyMovesConnectionsWithinItsGroup() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PermitFile(directory: directory)
        let (fixtureRegistry, existing) = fixture(operation: .read)
        let databaseA = PermitConnection(alias: "db-a", target: existing.target)
        let databaseB = PermitConnection(alias: "db-b", target: existing.target)
        let apiA = PermitConnection(alias: "api-a", target: ConnectionTarget(
            kind: .api, address: "https://example.invalid", resource: "sample", account: "example"))
        let apiB = PermitConnection(alias: "api-b", target: apiA.target)
        var registry = fixtureRegistry
        registry.connections = [apiB, existing, databaseB, apiA, databaseA]

        XCTAssertEqual(registry.orderedConnections(in: .database).map(\.id),
                       [databaseA.id, databaseB.id, existing.id])
        XCTAssertFalse(registry.moveConnection(databaseA.id, to: apiA.id))
        XCTAssertTrue(registry.moveConnection(databaseA.id, to: existing.id))
        XCTAssertTrue(registry.moveConnection(existing.id, to: databaseB.id))
        let databaseNew = PermitConnection(alias: "db-0", target: existing.target)
        let apiNew = PermitConnection(alias: "api-0", target: apiA.target)
        registry.connections += [databaseNew, apiNew]
        _ = try file.save(registry)

        let updated = try file.load()
        XCTAssertEqual(updated.orderedConnections(in: .database).map(\.id),
                       [existing.id, databaseB.id, databaseA.id, databaseNew.id])
        XCTAssertEqual(updated.orderedConnections(in: .api).map(\.id), [apiNew.id, apiA.id, apiB.id])
        let grant = try XCTUnwrap(updated.grants.first)
        XCTAssertEqual(updated.decision(for: grant.request(for: existing.alias), at: now) { _ in true }, .allowed)
    }

    func testAbstractAPIAuthorizationsStoreReadAndWriteWithoutAllowingConcreteCalls() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PermitFile(directory: directory)
        let connection = PermitConnection(alias: "example-api", displayName: "Example",
                                          target: ConnectionTarget(kind: .api))
        var registry = PermitRegistry()
        registry.connections = [connection]
        XCTAssertTrue(connection.canAuthorize)
        XCTAssertFalse(connection.target.isComplete)

        let read = PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
                               operation: .apiRead, purpose: "fixture", source: "test",
                               expiresAt: now.addingTimeInterval(300), grantedAt: now)
        var write = PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
                                operation: .apiWrite, purpose: "fixture", source: "test",
                                expiresAt: now.addingTimeInterval(300), grantedAt: now)
        XCTAssertTrue(registry.applyGrant(read, replacing: nil, at: now))
        write.route = "/sample"
        XCTAssertFalse(registry.applyGrant(write, replacing: nil, at: now))
        write.route = ""
        XCTAssertTrue(registry.applyGrant(write, replacing: nil, at: now))
        _ = try file.save(registry)
        registry = try file.load()

        let request = read.request(for: connection.alias)
        let writeRequest = write.request(for: connection.alias)
        let get = PermitRequest(connection: connection.alias, operation: .get, route: "/sample", purpose: "fixture")
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .apiScopeRequired)
        XCTAssertEqual(registry.decision(for: writeRequest, at: now) { _ in true }, .apiScopeRequired)
        XCTAssertEqual(registry.decision(for: get, at: now) { _ in true }, .incompleteTarget)

        registry.connections[0].target = ConnectionTarget(kind: .api, address: "https://example.invalid",
                                                         resource: "sample", account: "example")
        registry.connections[0].credentialID = UUID()
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .apiScopeRequired)
        XCTAssertEqual(registry.decision(for: get, at: now) { _ in true }, .noGrant)
    }

    private func fixture(operation: PermitOperation, route: String = "", batch: String = "")
        -> (PermitRegistry, PermitConnection) {
        let connection = PermitConnection(alias: "example",
                                          target: ConnectionTarget(kind: operation.isAPI ? .api : .postgresql,
                                                                   environment: "sample", address: operation.isAPI ? "https://example.invalid" : "example.invalid",
                                                                   resource: "sample", account: "example"),
                                          credentialID: UUID())
        var registry = PermitRegistry()
        registry.connections = [connection]
        registry.grants = [
            PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision, operation: operation,
                        route: route, purpose: "fixture", batch: batch, source: "test",
                        expiresAt: now.addingTimeInterval(60), grantedAt: now.addingTimeInterval(-60))
        ]
        return (registry, connection)
    }
}
