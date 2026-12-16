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

    private func fixtureCertificate() throws -> ServerCertificate {
        let url = root.appending(path: "fixture.pem")
        let generator = Process()
        generator.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        generator.arguments = ["req", "-new", "-newkey", "rsa:2048", "-x509", "-nodes", "-days", "1",
                               "-subj", "/CN=fixture.invalid", "-keyout", "/dev/null", "-out", url.path]
        generator.standardError = FileHandle.nullDevice
        try generator.run()
        generator.waitUntilExit()
        XCTAssertEqual(generator.terminationStatus, 0)
        return try ServerCertificate(file: url)
    }

    func testPreviewOnlySendsEndpointAndLeavesRegistrationUnchanged() async throws {
        let pin = try fixtureCertificate()
        let script = root.appending(path: "preview")
        try """
        #!/bin/sh
        test "$1" = "--certificate-preview" && test "$#" = 1 || exit 1
        read -r request
        printf '%s' "$request" > request.json
        echo '{"decision":"preview","certificate":"\(pin.der.base64EncodedString())"}'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let worker = SQLServerRead(executable: script)
        var target = registry.connections[0].target
        let original = registry.revision
        for (address, host, port) in [("example.invalid", "example.invalid", 1433),
                                      ("[::1]:11433", "::1", 11433)] {
            target.address = address
            let result = try await worker.fetchCertificate(for: target)
            XCTAssertEqual(result.der, pin.der)
            let input = try Data(contentsOf: root.appending(path: "request.json"))
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: Any])
            XCTAssertEqual(Set(request.keys), ["host", "port"])
            XCTAssertEqual(request["host"] as? String, host)
            XCTAssertEqual(request["port"] as? Int, port)
        }
        let saved = try file.load()
        XCTAssertEqual(saved.revision, original)
        XCTAssertNil(saved.connections[0].serverCertificate)
    }

    func testPreviewRejectsInvalidTargetAndCertificate() async throws {
        let script = root.appending(path: "invalid-preview")
        try """
        #!/bin/sh
        read -r request
        echo '{"decision":"preview","certificate":"YWJj"}'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let worker = SQLServerRead(executable: script)
        var target = registry.connections[0].target
        for (kind, code) in [(ConnectionKind.sqlServer, "certificate_invalid"), (.postgresql, "incomplete_target")] {
            target.kind = kind
            do {
                _ = try await worker.fetchCertificate(for: target)
                XCTFail("Unexpected certificate")
            } catch let error as DatabaseReadError { XCTAssertEqual(error.code, code) }
        }
    }

    func testImportSingleCertificateAndValidity() throws {
        let pin = try fixtureCertificate()
        let der = try ServerCertificate(data: pin.der)
        XCTAssertEqual(der.fingerprint, pin.fingerprint)
        XCTAssertEqual(der.fingerprint.count, 95)
        try pin.validate(at: pin.starts)
        XCTAssertThrowsError(try pin.validate(at: pin.starts.addingTimeInterval(-1)))
        XCTAssertThrowsError(try pin.validate(at: pin.expires))
        let pem = try Data(contentsOf: root.appending(path: "fixture.pem"))
        for invalid in [Data(), Data("not a certificate".utf8), pem + pem, pin.der + pin.der,
                        pem + Data("-----BEGIN PRIVATE KEY-----".utf8), Data(repeating: 0, count: 65537)] {
            XCTAssertThrowsError(try ServerCertificate(data: invalid))
        }
    }

    func testConfirmationAndSecondEditorSaveKeepSamePin() throws {
        let original = registry.connections[0]
        var draft = original
        let cert = try fixtureCertificate()
        // Simulate confirmation followed by the outer editor's Save button.
        let confirmation = ConfirmedCertificate(pin: cert, target: original.target, saveImmediately: true)
        try confirmation.apply(to: &draft)
        registry.connections[0] = draft
        registry = try file.save(registry)
        XCTAssertEqual(try file.verifiedTLSRegistry(for: draft).connections[0].serverCertificate, cert.der)
        XCTAssertThrowsError(try file.verifiedTLSRegistry(for: original))
        draft.displayName = "fixture"
        registry.connections[0] = draft
        registry = try file.save(registry)
        let reopened = try file.load().connections[0]
        XCTAssertEqual(reopened.serverCertificate, cert.der)
        XCTAssertEqual(reopened.credentialID, original.credentialID)
        XCTAssertEqual(reopened.targetRevision, original.targetRevision)
    }

    func testConfirmationCannotFollowChangedTarget() throws {
        var draft = registry.connections[0]
        let confirmation = ConfirmedCertificate(pin: try fixtureCertificate(), target: draft.target, saveImmediately: true)
        draft.target.address = "another.invalid"
        XCTAssertThrowsError(try confirmation.apply(to: &draft))
        XCTAssertNil(draft.serverCertificate)
        XCTAssertThrowsError(try file.verifiedTLSRegistry(for: draft))
    }

    func testPinIsPerTargetAndChangesStopInFlightRead() throws {
        let original = registry.connections[0]
        XCTAssertNil(original.serverCertificate)
        let cert = try fixtureCertificate()
        registry.connections[0].serverCertificate = cert.der
        registry = try file.save(registry)
        let saved = try file.load().connections[0]
        XCTAssertEqual(saved.serverCertificate, cert.der)
        let request = PermitRequest(connection: original.alias, operation: .read, purpose: "check")
        let db = DatabaseRead(file: file, credentialExists: { _ in true }, readCredential: { _ in "fixture" })
        try db.revalidate(saved, request: request)
        XCTAssertThrowsError(try db.revalidate(original, request: request))
        var copy = saved
        copy.target.address = "another.invalid"
        XCTAssertNil(copy.serverCertificate)
        copy = saved
        copy.target.kind = .postgresql
        XCTAssertNil(copy.serverCertificate)
        copy.serverCertificate = cert.der
        XCTAssertFalse(copy.isValid)
        registry.connections[0].serverCertificate = nil
        registry = try file.save(registry)
        XCTAssertThrowsError(try db.revalidate(saved, request: request))
        try db.revalidate(original, request: request)
    }

    func testPinnedRequestCannotDowngradeOrAcceptAgentOverride() throws {
        for key in ["pinned", "certificate", "serverCertificate", "trustServerCertificate"] {
            XCTAssertThrowsError(try ReadRequest(args.merging([key: true]) { $1 }))
        }
        registry.connections[0].serverCertificate = try fixtureCertificate().der
        registry = try file.save(registry)
        let script = root.appending(path: "old-worker")
        try "#!/bin/sh\nread -r input\necho connect\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let db = DatabaseRead(file: file, credentialExists: { _ in true }, readCredential: { _ in
            XCTFail("no secret for an incompatible worker")
            return ""
        })
        XCTAssertThrowsError(try db.run(ReadRequest(args), cancelled: { false }, server: SQLServerRead(executable: script))) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.code, "sqlserver_driver_unavailable")
        }
    }

    func testTLSGuidanceAndDiagnosticsUseOnlyFixedCodes() throws {
        for (code, hint) in SQLServerRead.guidance {
            let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1,
                "method": "tools/call", "params": ["name": "database_read", "arguments": args]])
            let reply = try XCTUnwrap(KomoMCP.respond(data, runQuery: { _ in throw DatabaseReadError(code) }))
            let result = try XCTUnwrap(reply["result"] as? [String: Any])
            let body = try XCTUnwrap(result["structuredContent"] as? [String: Any])
            XCTAssertEqual(Set(body.keys), ["decision", "requestId", "nextAction"])
            XCTAssertEqual(body["nextAction"] as? String, hint)
            XCTAssertEqual(DiagnosticEntry(action: .databaseRead, decision: code, durationMilliseconds: 1).decision, code)
        }
    }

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
