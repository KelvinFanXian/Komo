import Foundation
import XCTest
@testable import Komo

final class ConnectionPermitTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    func testConnectionBadgeOnlyShowsPauseWhenEveryEnabledGrantIsPaused() {
        let (registry, _) = fixture(operation: .read)
        var read = registry.grants[0]
        var write = read
        write.id = UUID()
        write.operation = .write
        write.pausedAt = now
        let status = ConnectionVisualStatus.active
        XCTAssertEqual(status.connectionBadge(for: [read, write]), .active)
        XCTAssertEqual(status.capabilityBadge(for: [read]), .active)
        XCTAssertEqual(status.capabilityBadge(for: [write]), .grantsPaused)
        XCTAssertEqual(ConnectionVisualStatus.missingCredential.connectionBadge(for: [read, write]), .missingCredential)
        XCTAssertEqual(ConnectionVisualStatus.ungranted.connectionBadge(for: []), .ungranted)
        for scope in [PermitPauseScope.connection, .group, .all] {
            XCTAssertEqual(ConnectionVisualStatus.paused(scope).connectionBadge(for: [read, write]), .paused(scope))
        }
        write.operation = .read
        XCTAssertEqual(status.capabilityBadge(for: [read, write]), .partiallyPaused)
        XCTAssertEqual(status.connectionBadge(for: [read, write]), .active)
        read.pausedAt = now
        XCTAssertEqual(status.connectionBadge(for: [read, write]), .grantsPaused)
        XCTAssertEqual(ConnectionVisualStatus.paused(.all).connectionBadge(for: [read, write]), .paused(.all))
    }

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

    func testRejectsFormerAPIOperations() throws {
        for operation in ["api_read", "api_write", "GET", "POST", "HEAD", "PATCH", "PUT", "DELETE"] {
            let input = try JSONSerialization.data(withJSONObject: [
                "connection": "sample", "operation": operation, "purpose": "check"
            ])
            XCTAssertThrowsError(try JSONDecoder().decode(PermitRequest.self, from: input))
        }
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
        var target = ConnectionTarget(kind: .postgresql, resource: "sample", account: "example")
        target.address = "example.invalid:5432"
        XCTAssertTrue(target.isComplete)
        target.address = "postgresql://example:fixture@example.invalid/sample"
        XCTAssertFalse(target.isComplete)
    }

    func testImportsIncompleteRecordWithoutGrantingExecution() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PermitFile(directory: directory)
        var connection = PermitConnection(alias: "example", target: ConnectionTarget(kind: .postgresql, environment: "sample"))
        let history = ImportedAuthorization(title: "Example", fields: [.init(label: "授权期限", value: "原批次")])
        XCTAssertFalse(connection.isValid)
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

        let request = PermitRequest(connection: "example", operation: .read, purpose: "fixture")
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .incompleteTarget)

        registry.connections[0].target.address = "example.invalid"
        registry.connections[0].target.resource = "sample"
        registry.connections[0].target.account = "example"
        registry.connections[0].credentialID = UUID()
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .noGrant)
    }

    func testSingleGrantPauseIsIndependentOfOtherPurposesOperationsAndParents() throws {
        let (initial, connection) = fixture(operation: .write)
        var registry = initial
        let write = registry.grants[0]
        var read = write
        read.id = UUID()
        read.operation = .read
        var other = write
        other.id = UUID()
        other.purpose = "other"
        registry.grants += [read, other]
        func decision(_ grant: PermitGrant) -> PermitDecision {
            registry.decision(for: grant.request(for: connection.alias), at: now) { _ in true }
        }

        XCTAssertTrue(registry.setGrantPaused(true, id: write.id, at: now))
        XCTAssertEqual(decision(write), .paused)
        XCTAssertEqual(decision(read), .allowed)
        XCTAssertEqual(decision(other), .allowed)
        registry.setAllPaused(true)
        registry.setPaused(true, for: .database)
        registry.connections[0].paused = true
        registry.setAllPaused(false)
        registry.setPaused(false, for: .database)
        registry.connections[0].paused = false
        XCTAssertEqual(decision(write), .paused)
        XCTAssertEqual(decision(read), .allowed)

        registry.connections[0].paused = true
        XCTAssertTrue(registry.setGrantPaused(false, id: write.id, at: now))
        XCTAssertEqual(decision(write), .paused)
        registry.connections[0].paused = false
        XCTAssertEqual(decision(write), .allowed)
        XCTAssertEqual(registry.grants[0].expiresAt, write.expiresAt)
    }

    func testPausedGrantSurvivesAdjustmentAndCannotReviveAfterRevokeOrExpiry() {
        let (initial, connection) = fixture(operation: .ddl)
        var registry = initial
        let first = registry.grants[0]
        XCTAssertTrue(registry.setGrantPaused(true, id: first.id, at: now))
        var replacement = first
        replacement.id = UUID()
        replacement.purpose = "updated"
        XCTAssertTrue(registry.applyGrant(replacement, replacing: first.id, at: now))
        XCTAssertFalse(registry.setGrantPaused(false, id: first.id, at: now))
        let request = replacement.request(for: connection.alias)
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in
            XCTFail("A paused grant must not consult the keychain")
            return true
        }, .paused)
        XCTAssertFalse(registry.setGrantPaused(false, id: replacement.id, at: replacement.expiresAt))
        XCTAssertEqual(registry.decision(for: request, at: replacement.expiresAt) { _ in true }, .noGrant)
        XCTAssertTrue(registry.revoke([replacement.id], for: connection, at: now))
        XCTAssertFalse(registry.setGrantPaused(false, id: replacement.id, at: now))
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .noGrant)
    }

    func testOnlyAnUnpausedMatchingGrantCanAllowAnOverlappingRequest() {
        let (initial, connection) = fixture(operation: .read)
        var registry = initial
        let first = registry.grants[0]
        var duplicate = first
        duplicate.id = UUID()
        registry.grants.append(duplicate)
        let request = first.request(for: connection.alias)
        XCTAssertTrue(registry.setGrantPaused(true, id: first.id, at: now))
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .allowed)
        XCTAssertTrue(registry.setGrantPaused(true, id: duplicate.id, at: now))
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .paused)
    }

    func testVersionFourGrantDefaultsToActiveAndPausePersistsOnSave() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PermitFile(directory: directory)
        let (initial, connection) = fixture(operation: .read)
        let data = try JSONEncoder().encode(initial)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        raw["version"] = 4
        let old = try JSONSerialization.data(withJSONObject: raw)
        XCTAssertEqual(try PermitRegistry.upgradedData(old), old)
        var registry = try JSONDecoder().decode(PermitRegistry.self, from: old)
        let grant = registry.grants[0]
        XCTAssertFalse(grant.isPaused)
        XCTAssertTrue(registry.setGrantPaused(true, id: grant.id, at: now))
        _ = try file.save(registry)
        let saved = try file.load()
        XCTAssertEqual(saved.version, PermitRegistry.currentVersion)
        XCTAssertEqual(saved.grants[0].pausedAt, now)
        XCTAssertEqual(saved.decision(for: grant.request(for: connection.alias), at: now) { _ in true }, .paused)
    }

    func testPauseScopesComposeAndResumingKeepsExistingGrants() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PermitFile(directory: directory)
        let (dbRegistry, database) = fixture(operation: .read)
        let (redisRegistry, redisFixture) = fixture(operation: .read)
        var redis = redisFixture
        redis.alias = "sample-redis"
        redis.target = ConnectionKind.redis.newTarget
        redis.target.address = "localhost"
        var registry = dbRegistry
        registry.connections.append(redis)
        registry.grants.append(contentsOf: redisRegistry.grants)
        let read = PermitRequest(connection: database.alias, operation: .read, purpose: "fixture")
        let redisRead = PermitRequest(connection: redis.alias, operation: .read, purpose: "fixture")

        func verify(_ databaseDecision: PermitDecision, _ redisDecision: PermitDecision) {
            XCTAssertEqual(registry.decision(for: read, at: now) { _ in true }, databaseDecision)
            XCTAssertEqual(registry.decision(for: redisRead, at: now) { _ in true }, redisDecision)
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
        XCTAssertEqual(registry.version, PermitRegistry.currentVersion)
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
        let redisA = PermitConnection(alias: "redis-a", target: ConnectionTarget(
            kind: .redis, address: "example.invalid", resource: "0", account: "example"))
        let redisB = PermitConnection(alias: "redis-b", target: redisA.target)
        var registry = fixtureRegistry
        registry.connections = [redisB, existing, databaseB, redisA, databaseA]

        XCTAssertEqual(registry.orderedConnections(in: .database).map(\.id),
                       [databaseA.id, databaseB.id, existing.id])
        XCTAssertFalse(registry.moveConnection(databaseA.id, to: redisA.id))
        XCTAssertTrue(registry.moveConnection(databaseA.id, to: existing.id))
        XCTAssertTrue(registry.moveConnection(existing.id, to: databaseB.id))
        let databaseNew = PermitConnection(alias: "db-0", target: existing.target)
        let redisNew = PermitConnection(alias: "redis-0", target: redisA.target)
        registry.connections += [databaseNew, redisNew]
        _ = try file.save(registry)

        let updated = try file.load()
        XCTAssertEqual(updated.orderedConnections(in: .database).map(\.id),
                       [existing.id, databaseB.id, databaseA.id, databaseNew.id])
        XCTAssertEqual(updated.orderedConnections(in: .redis).map(\.id), [redisNew.id, redisA.id, redisB.id])
        let grant = try XCTUnwrap(updated.grants.first)
        XCTAssertEqual(updated.decision(for: grant.request(for: existing.alias), at: now) { _ in true }, .allowed)
    }

    func testNewDatabaseKindsAndAllowedOperations() throws {
        XCTAssertEqual(ConnectionKind.allCases, [.postgresql, .sqlServer, .mysql, .redis])
        for kind in [ConnectionKind.mysql, .redis] {
            var target = kind.newTarget
            target.address = "localhost"
            if kind == .mysql {
                XCTAssertFalse(target.isComplete)
                target.account = "demo"
                target.resource = "sample"
            } else {
                XCTAssertEqual(target.account, "default")
                XCTAssertEqual(target.resource, "0")
                for bad in ["-1", "a", "", "0.1", "1e3", " 0"] {
                    var invalid = target
                    invalid.resource = bad
                    XCTAssertFalse(invalid.isComplete)
                }
            }
            XCTAssertTrue(target.isComplete)
            let connection = PermitConnection(alias: "sample", target: target, credentialID: UUID())
            var registry = PermitRegistry()
            registry.connections = [connection]
            for operation in PermitOperation.allCases {
                let grant = PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
                                        operation: operation, purpose: "check", source: "fixture",
                                        expiresAt: now.addingTimeInterval(30), grantedAt: now)
                let supported = kind != .redis || [.read, .write].contains(operation)
                XCTAssertEqual(registry.applyGrant(grant, replacing: nil, at: now), supported)
                if !supported { registry.grants.append(grant) }
                let request = grant.request(for: connection.alias)
                XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, supported ? .allowed : .wrongOperation)
                registry.setPaused(true, for: connection.group)
                XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .paused)
                registry.setPaused(false, for: connection.group)
            }
        }
    }

    func testDeleteRemovesHistoryAndNeverRevivesGrantOnAliasReuse() throws {
        var (registry, connection) = fixture(operation: .read)
        let credential = try XCTUnwrap(connection.credentialID)
        var other = connection
        other.id = UUID()
        other.alias = "other"
        registry.connections.append(other)
        var historic = registry.grants[0]
        historic.id = UUID()
        historic.revokedAt = now
        registry.grants.append(historic)
        let request = registry.grants[0].request(for: connection.alias)
        XCTAssertTrue(registry.deleteConnection(connection.id))
        XCTAssertFalse(registry.deleteConnection(connection.id))
        XCTAssertTrue(registry.grants.isEmpty)
        XCTAssertTrue(registry.referencesCredential(credential))
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .unknownConnection)
        connection.id = UUID()
        connection.credentialID = UUID()
        registry.connections.append(connection)
        XCTAssertEqual(registry.decision(for: request, at: now) { _ in true }, .noGrant)
        XCTAssertTrue(registry.deleteConnection(other.id))
        XCTAssertFalse(registry.referencesCredential(credential))
    }

    func testUpgradeMixedRegistryPreservesDatabaseOnlyAndIsIdempotent() throws {
        let (registry, connection) = fixture(operation: .read)
        typealias Record = [String: Any]
        let encoded = try JSONEncoder().encode(registry)
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? Record)
        root["version"] = 3
        var connections = try XCTUnwrap(root["connections"] as? [Record])
        var grants = try XCTUnwrap(root["grants"] as? [Record])
        let id = UUID().uuidString
        connections.append(["id": id, "alias": "former-api", "target": ["kind": "api"]])
        grants.append(["connectionID": id, "operation": "api_write"])
        grants.append(["connectionID": UUID().uuidString, "operation": "GET"])
        root["connections"] = connections
        root["grants"] = grants
        root["pauseSettings"] = ["all": false, "groups": ["api", "database"]]
        root["manuallyOrderedGroups"] = ["api", "database"]
        let mixed = try JSONSerialization.data(withJSONObject: root)
        let cleaned = try PermitRegistry.upgradedData(mixed)
        XCTAssertNil(cleaned.range(of: Data("former-api".utf8)))
        XCTAssertNil(cleaned.range(of: Data("api_write".utf8)))
        XCTAssertEqual(try PermitRegistry.upgradedData(cleaned), cleaned)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let file = PermitFile(directory: directory)
        XCTAssertTrue(FileManager.default.createFile(atPath: directory.appending(path: "registry.json").path,
                                                     contents: mixed, attributes: [.posixPermissions: 0o600]))
        try file.prepare()
        try file.prepare()
        var result = try file.load()
        XCTAssertEqual(result.connections.map(\.id), [connection.id])
        XCTAssertEqual(result.grants.map(\.id), registry.grants.map(\.id))
        XCTAssertTrue(result.isPaused(.database))
        XCTAssertFalse(result.isPaused(.redis))
        result.setPaused(false, for: .database)
        let request = registry.grants[0].request(for: connection.alias)
        XCTAssertEqual(result.decision(for: request, at: now) { _ in true }, .allowed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: ".upgrade-backup").path))
    }

    private func fixture(operation: PermitOperation, route: String = "", batch: String = "")
        -> (PermitRegistry, PermitConnection) {
        let connection = PermitConnection(alias: "example",
                                          target: ConnectionTarget(kind: .postgresql,
                                                                   environment: "sample", address: "example.invalid",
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
