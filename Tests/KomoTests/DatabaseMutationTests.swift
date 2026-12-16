import Foundation
import XCTest
@testable import Komo

final class DatabaseMutationTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString, isDirectory: true)
    private var file: PermitFile!
    private var registry = PermitRegistry()
    private var events = [String]()
    private var input = MutationRequest(connection: "demo", purpose: "check", operation: .write,
                                        sql: "INSERT INTO items(id) VALUES (1)", expectedRows: 1)
    private let ddl = MutationRequest(connection: "demo", purpose: "check", operation: .ddl,
                                      sql: "CREATE TABLE items(id bigint PRIMARY KEY)")
    private var database: DatabaseRead {
        DatabaseRead(file: file, credentialExists: { _ in true }, readCredential: { _ in
            XCTFail("Unexpected credential lookup")
            throw DatabaseReadError("credential_unavailable")
        })
    }

    override func setUpWithError() throws {
        file = PermitFile(directory: root.appending(path: "vault"))
        let target = ConnectionTarget(kind: .postgresql, address: "example.invalid", resource: "fixture", account: "demo")
        let connection = PermitConnection(alias: "demo", target: target, credentialID: UUID())
        registry.connections = [connection]
        registry.grants = [.write, .ddl].map { operation in
            PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
                        operation: operation, purpose: "check", source: "fixture",
                        expiresAt: .now.addingTimeInterval(180), grantedAt: .now.addingTimeInterval(-60))
        }
        registry = try file.save(registry)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testSingleStatementGrammarAndDistinctOperations() throws {
        let writes = [
            "INSERT INTO public.items(id, label) VALUES (1, 'A; B'), (2, 'it''s ok') ON CONFLICT (id) DO UPDATE SET label=EXCLUDED.label;",
            "INSERT INTO items(id, code, label) VALUES (1, 'A', 'new') ON CONFLICT (id) DO UPDATE SET label=EXCLUDED.label WHERE items.code=EXCLUDED.code",
            "INSERT INTO items VALUES (1, NULL, true, -8.25, NOW()) ON CONFLICT DO NOTHING",
            "update items set label='修改', price=1.25 where id in (1,2) AND (flag IS NULL OR id>=3)",
            "DELETE FROM \"items\" WHERE id = 12;"
        ]
        let changes = [
            "CREATE TABLE IF NOT EXISTS items (id BIGSERIAL PRIMARY KEY, label VARCHAR(100) NOT NULL, amount NUMERIC(12,2), created TIMESTAMP DEFAULT CURRENT_TIMESTAMP)",
            "ALTER TABLE items ADD COLUMN IF NOT EXISTS flag boolean DEFAULT false, ALTER COLUMN label TYPE text",
            "CREATE UNIQUE INDEX items_key ON public.items (id, label)",
            "DROP INDEX IF EXISTS public.items_key", "ALTER TABLE items DROP COLUMN flag",
            "DROP TABLE IF EXISTS items", "COMMENT ON COLUMN public.items.label IS '说明'",
            "ALTER SEQUENCE public.items_id_seq RESTART WITH 1001"
        ]
        for sql in writes + changes {
            let write = writes.contains(sql)
            _ = try PostgresMutation(sql: sql, operation: write ? .write : .ddl)
            XCTAssertThrowsError(try PostgresMutation(sql: sql, operation: write ? .ddl : .write))
        }
        for sql in ["", "DELETE FROM items", "DELETE FROM items WHERE TRUE = TRUE",
                    "DELETE FROM items WHERE 1=1", "UPDATE items SET flag=true", "INSERT INTO t SELECT * FROM s",
                    "UPDATE t SET x=1 WHERE id=1 RETURNING *", "DELETE FROM t WHERE id=1; COMMIT",
                    "WITH x AS (DELETE FROM t) SELECT * FROM x", "SELECT 1", "COMMIT", "COPY t FROM STDIN",
                    "INSERT INTO t VALUES (f())", "CREATE TABLE t AS SELECT * FROM s", "TRUNCATE t",
                    "ALTER TABLE t DISABLE TRIGGER ALL", "CREATE FUNCTION test()", "GRANT ALL ON t TO u",
                    "INSERT INTO t VALUES ('a') -- comment", "DELETE FROM t WHERE id=1\0", "DROP TABLE t CASCADE",
                    "DROP TABLE t; DROP TABLE s", "CREATE TABLE t(x int DEFAULT f())", "ALTER ROLE u LOGIN",
                    "DO $$ BEGIN END $$", "UPDATE t SET x=1 WHERE id=1 /* */", "INSERT INTO t VALUES ('unclosed)",
                    "INSERT INTO items(id) VALUES (1) ON CONFLICT (id) DO UPDATE SET id=EXCLUDED.id WHERE id=id",
                    "INSERT INTO items(id) VALUES (1) ON CONFLICT (id) DO UPDATE SET id=EXCLUDED.id WHERE other.id=EXCLUDED.id",
                    "ALTER SEQUENCE items_id_seq RESTART WITH -1", "ALTER SEQUENCE items_id_seq RESTART WITH 0",
                    "ALTER SEQUENCE items_id_seq OWNED BY items.id",
                    String(repeating: "x", count: 98_305)] {
            for op in [PermitOperation.write, .ddl] {
                XCTAssertThrowsError(try PostgresMutation(sql: sql, operation: op))
            }
        }
    }

    private func perform(_ input: MutationRequest, tag: String = "INSERT 0 1", rows: Int? = 1,
                         before: @escaping () throws -> Void = {}, during: @escaping () throws -> Void = {},
                         commit: @escaping () throws -> Void = {}) throws -> [String: Any] {
        events.removeAll()
        return try database.mutate(input) { _, request in
            XCTAssertEqual(request.operation, input.operation)
            events.append("open")
            return MutationSession(begin: { self.events.append("begin"); try before() },
                execute: { statement in
                    XCTAssertEqual(statement, input.sql)
                    self.events.append("execute")
                    try during()
                    return (tag, rows)
                }, commit: { self.events.append("commit"); try commit() },
                rollback: { self.events.append("rollback") }, close: { self.events.append("close") })
        }
    }

    func testTransactionDoesNotReturnDataOrSubmitOnMismatch() throws {
        let result = try perform(input)
        XCTAssertEqual(events, ["open", "begin", "execute", "commit", "close"])
        XCTAssertEqual(Set(result.keys), ["decision", "committed", "command", "affectedRows"])
        XCTAssertEqual(result["affectedRows"] as? Int, 1)
        let change = try perform(ddl, tag: "CREATE TABLE", rows: nil)
        XCTAssertEqual(Set(change.keys), ["decision", "committed", "command"])
        XCTAssertEqual(change["committed"] as? Bool, true)
        XCTAssertThrowsError(try perform(input, tag: "INSERT 0 2", rows: 2)) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.code, "row_count_mismatch")
        }
        XCTAssertEqual(events, ["open", "begin", "execute", "rollback", "close"])
        XCTAssertThrowsError(try perform(ddl, tag: "UPDATE 2", rows: 2))
        XCTAssertFalse(events.contains("commit"))
        XCTAssertThrowsError(try perform(input, during: { throw DatabaseReadError("database_query_failed") }))
        XCTAssertEqual(events.suffix(2), ["rollback", "close"])
        XCTAssertThrowsError(try perform(input, commit: { throw DatabaseReadError("database_query_failed") })) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.code, "commit_unknown")
        }
        XCTAssertEqual(events.filter { $0 == "execute" }.count, 1)
    }

    func testChecksAgainBeforeExecutionAndBeforeCommit() throws {
        XCTAssertThrowsError(try perform(input, before: {
            self.registry.setAllPaused(true)
            self.registry = try self.file.save(self.registry)
        }))
        XCTAssertEqual(events, ["open", "begin", "rollback", "close"])
        registry.setAllPaused(false)
        registry = try file.save(registry)
        for action in ["pause", "revoke", "expire", "target", "credential"] {
            let saved = registry
            XCTAssertThrowsError(try perform(input, during: {
                switch action {
                case "pause": self.registry.grants[0].pausedAt = .now
                case "revoke": self.registry.grants[0].revokedAt = .now
                case "expire": self.registry.grants[0].expiresAt = .now
                case "target": self.registry.connections[0].targetRevision = UUID()
                default: self.registry.connections[0].credentialID = UUID()
                }
                self.registry = try self.file.save(self.registry)
            }))
            XCTAssertEqual(events, ["open", "begin", "execute", "rollback", "close"])
            registry.connections = saved.connections
            registry.grants = saved.grants
            registry = try file.save(registry)
        }
        XCTAssertThrowsError(try perform(ddl, tag: "CREATE TABLE", rows: nil, during: {
            self.registry.setPaused(true, for: .database)
            self.registry = try self.file.save(self.registry)
        }))
        XCTAssertEqual(events.suffix(2), ["rollback", "close"])
    }

    func testNoCrossGrantOrUnmanagedDatabaseFallback() throws {
        registry.grants[0].operation = .read
        registry = try file.save(registry)
        XCTAssertThrowsError(try perform(input))
        XCTAssertTrue(events.isEmpty)
        registry.grants[0].operation = .write
        registry.grants[1].operation = .program
        registry = try file.save(registry)
        XCTAssertThrowsError(try perform(ddl))
        XCTAssertTrue(events.isEmpty)
        registry.grants[0].purpose = "only"
        registry = try file.save(registry)
        XCTAssertThrowsError(try perform(input))
        XCTAssertTrue(events.isEmpty)
        registry.grants[0].purpose = "check"
        registry.connections[0].target.kind = .mysql
        registry = try file.save(registry)
        XCTAssertThrowsError(try perform(input)) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.code, "unsupported_database")
        }
        XCTAssertTrue(events.isEmpty)
    }

    func testMCPThroughIPCUsesToolOperationAndOnlyReturnsSummary() throws {
        let client = PermitServiceClient(directory: root.appending(path: "ipc").path)
        func call(_ tool: String, _ args: [String: Any]) throws -> [String: Any] {
            let request = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": args]
            ])
            let reply = KomoMCP.respond(request, runQuery: client.databaseRead, mutate: client.mutate)
            let result = try XCTUnwrap(reply?["result"] as? [String: Any])
            let payload = try XCTUnwrap(result["structuredContent"] as? [String: Any])
            XCTAssertEqual(result["isError"] as? Bool, (payload["decision"] as? String) != "allowed")
            return payload
        }
        let args: [String: Any] = ["connection": "demo", "sql": input.sql, "expectedRows": 1]
        XCTAssertEqual(try call("database_write", args)["decision"] as? String, "service_unavailable")
        let service = try PermitService(directory: client.directory, mutate: { input in
            let parsed = try PostgresMutation(sql: input.sql, operation: input.operation)
            guard input.connection == "demo", input.purpose == (input.operation == .write ? "check" : "custom") else {
                throw DatabaseReadError("no_valid_grant")
            }
            return ["decision": "allowed", "command": parsed.command, "committed": true,
                    "affectedRows": input.expectedRows ?? 0, "internal": "private"]
        })
        defer { withExtendedLifetime(service) {} }
        let summary = try call("database_write", args)
        XCTAssertEqual(summary["affectedRows"] as? Int, 1)
        XCTAssertNil(summary["internal"])
        let ddlArgs = ["connection": "demo", "sql": ddl.sql, "purpose": "custom"]
        XCTAssertEqual(try call("database_ddl", ddlArgs)["command"] as? String, "CREATE TABLE")
        XCTAssertEqual(try call("database_write", ddlArgs)["decision"] as? String, "unsupported_statement")
        for bad in [["expectedRows": -1], ["expectedRows": true], ["expectedRows": 1.25],
                    ["purpose": ""], ["operation": "ddl"], ["address": "other"]] as [[String: Any]] {
            XCTAssertEqual(try call("database_write", args.merging(bad) { _, b in b })["decision"] as? String,
                           "invalid_request")
        }
        XCTAssertEqual(try call("database_ddl", args)["decision"] as? String, "invalid_request")
    }
}
