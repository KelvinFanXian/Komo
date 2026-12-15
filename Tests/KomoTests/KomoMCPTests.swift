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
        _ = try file.save(registry)
        XCTAssertEqual(try call(purpose: "fixture", database: database), "credential_unavailable")
        XCTAssertEqual(credentialReads, 1)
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
