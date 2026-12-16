import Foundation
import XCTest
@testable import Komo

final class SQLServerReadTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString, isDirectory: true)
    private lazy var file = PermitFile(directory: root.appending(path: "vault"))
    private var registry = PermitRegistry()
    private let args: [String: Any] = [
        "connection": "demo", "sql": "SELECT id FROM dbo.items WHERE id>@after ORDER BY id",
        "parameters": [["name": "after", "type": "bigint", "value": "9223372036854775806"]]
    ]

    override func setUpWithError() throws {
        let connection = PermitConnection(alias: "demo", target: ConnectionTarget(kind: .sqlServer,
            address: "example.invalid", resource: "sample", account: "reader"), credentialID: UUID())
        registry.connections = [connection]
        registry.grants = [PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
            operation: .read, purpose: "check", source: "test", expiresAt: Date().addingTimeInterval(300),
            grantedAt: Date().addingTimeInterval(-10))]
        registry = try file.save(registry)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testReadIPCAndDiagnosticTrace() throws {
        let log = DiagnosticLog(directory: root.appending(path: "diagnostics"))
        let client = PermitServiceClient(directory: root.appending(path: "ipc").path)
        let server = try PermitService(directory: client.directory, read: { input, _ in
            guard input.parameters.first?.value == "9223372036854775806", input.purpose == "check"
            else { throw DatabaseReadError("invalid_parameters") }
            return ["decision": "allowed", "requestId": input.id.uuidString, "returnedRows": 0,
                    "rows": [], "columns": ["id"], "truncated": false]
        }, diagnostics: log)
        defer { withExtendedLifetime(server) {} }
        let request = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "database_read", "arguments": args]
        ])
        let response = KomoMCP.respond(request, runQuery: client.databaseRead)
        let result = try XCTUnwrap(response?["result"] as? [String: Any])
        let body = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        let entry = try XCTUnwrap(log.recent().first)
        XCTAssertEqual(body["requestId"] as? String, entry.id.uuidString)
        XCTAssertEqual(entry.returnedRows, 0)
        XCTAssertFalse(entry.summary.contains("9223372036854775806"))
        XCTAssertThrowsError(try ReadRequest(args.merging(["host": "example.invalid"]) { $1 }))
        XCTAssertThrowsError(try ReadRequest(args.merging(["parameters": [["name":"x","type":"int","value":1]]]) { $1 }))
    }

    func testIPCCancellationInterruptsRead() throws {
        let client = PermitServiceClient(directory: root.appending(path: "ipc").path)
        let token = ReadCancellation()
        let server = try PermitService(directory: client.directory, read: { _, stopped in
            token.cancel()
            let deadline = Date().addingTimeInterval(2)
            while !stopped() && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            throw DatabaseReadError(stopped() ? "query_cancelled" : "query_timeout")
        }, diagnostics: DiagnosticLog(directory: root.appending(path: "diagnostics")))
        defer { withExtendedLifetime(server) {} }
        XCTAssertThrowsError(try client.databaseRead(ReadRequest(args), cancellation: token)) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.code, "query_cancelled")
        }
    }

    func testPermissionRecheckedAfterCredentialAndBeforeReturningRows() throws {
        let script = root.appending(path: "fixture")
        try """
        #!/bin/sh
        read -r query
        echo connect
        read -r target
        echo execute
        read -r go
        if [ "$go" = ok ]; then
          echo '{"decision":"allowed","returnedRows":1,"rows":[["00017"]],"columns":["id"],"truncated":false}'
        fi
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let server = SQLServerRead(executable: script)
        let input = try ReadRequest(args)
        var reads = 0
        let database = DatabaseRead(file: file, credentialExists: { _ in true }, readCredential: { _ in
            reads += 1
            return "fixture"
        })
        let reply = try database.run(input, cancelled: { false }, server: server)
        XCTAssertEqual(reply["rows"] as? [[String]], [["00017"]])
        XCTAssertEqual(reads, 1)
        let file = file
        var checks = 0
        let changing = DatabaseRead(file: file, credentialExists: { _ in
            checks += 1
            if checks == 4 {
                self.registry.connections[0].paused = true
                _ = try? file.save(self.registry)
            }
            return true
        }, readCredential: { _ in "fixture" })
        XCTAssertThrowsError(try changing.run(input, cancelled: { false }, server: server)) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.code, "paused")
        }
        XCTAssertThrowsError(try database.run(input, cancelled: { false }, server: server))
        XCTAssertEqual(reads, 1)
    }
}
