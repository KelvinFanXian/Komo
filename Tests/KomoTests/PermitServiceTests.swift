import Foundation
import XCTest
@testable import Komo

final class PermitServiceTests: XCTestCase {
    func testLiveChecksAndShutdownWithValidRegistration() throws {
        let directory = "/private/tmp/" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let file = PermitFile(directory: URL(fileURLWithPath: directory).appending(path: "fixture"))
        let credential = UUID()
        let connection = PermitConnection(alias: "sample",
            target: ConnectionTarget(kind: .postgresql, address: "localhost:5432",
                                     resource: "sample", account: "reader"), credentialID: credential)
        var registry = PermitRegistry()
        registry.connections = [connection]
        registry.grants = [PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
            operation: .read, purpose: "check", source: "test", expiresAt: Date().addingTimeInterval(600),
            grantedAt: Date().addingTimeInterval(-10))]
        registry = try file.save(registry)
        let client = PermitServiceClient(directory: directory + "/service")
        let input = Data(#"{"connection":"sample","operation":"read","purpose":"check"}"#.utf8)
        XCTAssertEqual(client.check(input), .serviceUnavailable)
        let check: @Sendable (Data) -> PermitDecision = {
            PermitService.evaluate($0, file: file, credentialExists: { $0 == credential })
        }
        do {
            let service = try PermitService(directory: client.directory, check: check)
            defer { withExtendedLifetime(service) {} }
            XCTAssertThrowsError(try PermitService(directory: client.directory))
            XCTAssertEqual(client.check(input), .allowed)
            XCTAssertEqual(client.check(Data()), .invalidRequest)
            registry.connections[0].paused = true
            registry = try file.save(registry)
            XCTAssertEqual(client.check(input), .paused)
            registry.connections[0].paused = false
            let grantID = registry.grants[0].id
            XCTAssertTrue(registry.setGrantPaused(true, id: grantID, at: .now))
            registry = try file.save(registry)
            XCTAssertEqual(client.check(input), .paused)
            XCTAssertTrue(registry.setGrantPaused(false, id: grantID, at: .now))
            _ = try file.save(registry)
            XCTAssertEqual(client.check(input), .allowed)
        }
        XCTAssertEqual(client.check(input), .serviceUnavailable)
        let restarted = try PermitService(directory: client.directory, check: check)
        withExtendedLifetime(restarted) { XCTAssertEqual(client.check(input), .allowed) }
    }

    func testMCPOnlyForwardsWhileServiceIsRunning() throws {
        let directory = "/private/tmp/" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let client = PermitServiceClient(directory: directory)
        func call(_ purpose: String) throws -> [String: Any] {
            let request = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "database_read", "arguments": [
                    "connection": "sample", "purpose": purpose, "sql": "SELECT 1"
                ]]
            ])
            let result = try XCTUnwrap(KomoMCP.respond(request, runQuery: client.databaseRead)?["result"] as? [String: Any])
            let content = try XCTUnwrap(result["structuredContent"] as? [String: Any])
            XCTAssertEqual(result["isError"] as? Bool, content["decision"] as? String != "allowed")
            return content
        }
        XCTAssertEqual(try call("check")["decision"] as? String, "service_unavailable")
        do {
            let service = try PermitService(directory: directory, read: { request, _ in
                guard request.connection == "sample", request.purpose == "check", request.sql == "SELECT 1" else {
                    throw DatabaseReadError("no_valid_grant")
                }
                return ["decision": "allowed", "rows": [["1"]]]
            })
            defer { withExtendedLifetime(service) {} }
            XCTAssertEqual(try call("check")["rows"] as? [[String]], [["1"]])
            XCTAssertEqual(try call("other")["decision"] as? String, "no_valid_grant")
        }
        XCTAssertEqual(try call("check")["decision"] as? String, "service_unavailable")
    }
}
