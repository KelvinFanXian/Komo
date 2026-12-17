import Foundation
import XCTest
@testable import Komo

final class KomoMCPTests: XCTestCase {
    func testReportsDenialsBeforeOpeningDatabaseAndRechecksPause() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PermitFile(directory: directory)
        let credentialID = UUID()
        let connection = PermitConnection(
            alias: "fixture",
            target: ConnectionTarget(kind: .postgresql, address: "localhost:5432",
                                     resource: "sample", account: "reader"),
            credentialID: credentialID
        )
        let now = Date()
        var registry = PermitRegistry()
        registry.connections = [connection]
        registry.grants = [
            PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
                        operation: .read, purpose: "fixture", source: "test",
                        expiresAt: now.addingTimeInterval(3_600), grantedAt: now)
        ]
        registry = try file.save(registry)
        var credentialReads = 0
        let database = DatabaseRead(file: file, credentialExists: { $0 == credentialID },
                                    readCredential: { _ in
            credentialReads += 1
            throw DatabaseReadError("fixture_stops_before_connection")
        })

        XCTAssertEqual(try call(purpose: "other", database: database), "no_valid_grant")
        XCTAssertEqual(credentialReads, 0)

        registry.connections[0].paused = true
        registry = try file.save(registry)
        XCTAssertEqual(try call(purpose: "fixture", database: database), "paused")
        XCTAssertEqual(credentialReads, 0)

        registry.connections[0].paused = false
        let grantID = registry.grants[0].id
        XCTAssertTrue(registry.setGrantPaused(true, id: grantID, at: .now))
        registry = try file.save(registry)
        XCTAssertEqual(try call(purpose: "fixture", database: database), "paused")
        XCTAssertEqual(credentialReads, 0)
        XCTAssertTrue(registry.setGrantPaused(false, id: grantID, at: .now))
        _ = try file.save(registry)
        XCTAssertEqual(try call(purpose: "fixture", database: database), "credential_unavailable")
        XCTAssertEqual(credentialReads, 1)
    }

    func testProbeUsesReadPermissionAndRechecksBeforeContact() throws {
        for kind in [ConnectionKind.mysql, .redis] {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = PermitFile(directory: directory)
            var target = kind.newTarget
            target.address = "example.invalid"
            if kind == .mysql { target.account = "reader"; target.resource = "sample" }
            let connection = PermitConnection(alias: "sample", target: target, credentialID: UUID())
            var registry = PermitRegistry()
            registry.connections = [connection]
            registry.grants = [PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
                                          operation: .read, purpose: "check", source: "test",
                                          expiresAt: Date().addingTimeInterval(300), grantedAt: Date().addingTimeInterval(-5))]
            registry = try file.save(registry)
            var reads = 0
            let database = DatabaseRead(file: file, credentialExists: { _ in true }, readCredential: { _ in
                reads += 1
                return "fixture"
            })
            var attempts = 0
            let connect: DatabaseRead.Probe = { received, _, check in
                try check()
                XCTAssertEqual(received, target)
                attempts += 1
            }
            XCTAssertThrowsError(try database.probe(connection: "sample", purpose: "other", connect: connect))
            XCTAssertEqual(reads, 0)
            let grantID = registry.grants[0].id
            XCTAssertTrue(registry.setGrantPaused(true, id: grantID, at: .now))
            registry = try file.save(registry)
            XCTAssertThrowsError(try database.probe(connection: "sample", purpose: "check", connect: connect)) {
                XCTAssertEqual(($0 as? DatabaseReadError)?.code, "paused")
            }
            XCTAssertEqual(reads, 0)
            XCTAssertTrue(registry.setGrantPaused(false, id: grantID, at: .now))
            registry = try file.save(registry)
            let reply = try database.probe(connection: "sample", purpose: "check", connect: connect)
            XCTAssertEqual(reply["connected"] as? Bool, true)
            XCTAssertEqual(Set(reply.keys), ["decision", "connected"])
            XCTAssertThrowsError(try database.probe(connection: "sample", purpose: "check") { _, _, check in
                registry.setAllPaused(true)
                _ = try file.save(registry)
                try check()
                attempts += 1
            }) { XCTAssertEqual(($0 as? DatabaseReadError)?.code, "paused") }
            XCTAssertEqual(attempts, 1)
        }
    }

    func testMCPProbeForwardsNoSQLAndFailsClosedWhenOffline() throws {
        let directory = "/private/tmp/" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let client = PermitServiceClient(directory: directory)
        func call(_ args: [String: String]) throws -> [String: Any] {
            let request = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "database_probe", "arguments": args]
            ])
            return try XCTUnwrap(KomoMCP.respond(request, runQuery: client.databaseRead, probe: client.probe))
        }
        let args = ["connection": "sample", "purpose": "check"]
        let offline = try XCTUnwrap(call(args)["result"] as? [String: Any])
        XCTAssertEqual(offline["isError"] as? Bool, true)
        let service = try PermitService(directory: directory, probe: { alias, purpose in
            guard alias == "sample", purpose == "check" else { throw DatabaseReadError("no_valid_grant") }
            return ["decision": "allowed", "connected": true]
        })
        defer { withExtendedLifetime(service) {} }
        let online = try XCTUnwrap(call(args)["result"] as? [String: Any])
        XCTAssertEqual(online["isError"] as? Bool, false)
        XCTAssertNotNil(try call(["connection": "sample", "purpose": "check", "sql": "SELECT 1"])["error"])
    }

    func testUpgradeGuidanceOnlyForUnsupportedOperations() throws {
        let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1,
            "method": "tools/call", "params": ["name": "database_read",
            "arguments": ["connection": "fixture", "sql": "SELECT 1"]]])
        for code in ["unsupported_statement", "unsupported_database", "no_valid_grant", "paused", "query_timeout"] {
            let reply = KomoMCP.respond(data, runQuery: { _ in throw DatabaseReadError(code) },
                                        program: { _ in XCTFail("no fallback"); return [:] })
            let result = try XCTUnwrap(reply?["result"] as? [String: Any])
            XCTAssertEqual(result["isError"] as? Bool, true)
            let payload = try XCTUnwrap(result["structuredContent"] as? [String: Any])
            XCTAssertNotNil(payload["requestId"])
            XCTAssertEqual(payload["decision"] as? String, code)
            if code == "no_valid_grant" {
                let hint = try XCTUnwrap(payload["nextAction"] as? String)
                XCTAssertTrue(hint.contains("禁止改换口令"))
                XCTAssertFalse(hint.contains("创建"))
                XCTAssertNil(payload["grantReviewIndexes"])
            }
            XCTAssertEqual((payload["nextAction"] as? String)?.contains("升级 Komo") == true,
                           code.hasPrefix("unsupported_"))
        }
    }

    private func call(purpose: String, database: DatabaseRead) throws -> String? {
        let request = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": [
                "name": "database_read",
                "arguments": ["connection": "fixture", "purpose": purpose, "sql": "SELECT 1"]
            ]
        ])
        let response = try XCTUnwrap(KomoMCP.respond(request, runQuery: database.run))
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        return (result["structuredContent"] as? [String: Any])?["decision"] as? String
    }
}
