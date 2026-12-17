import AppKit
import CryptoKit
import SwiftUI
import Foundation
import XCTest
@testable import Komo

final class ProgramLaunchTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString, isDirectory: true)
    private var file: PermitFile!
    private var registry = PermitRegistry()
    private var request: ProgramRequest!
    private var reads = 0
    private var approvals = 0
    private var runner: ProgramLaunch {
        ProgramLaunch(database: DatabaseRead(file: file, credentialExists: { _ in true }, readCredential: { id in
            self.reads += 1
            return id.uuidString
        }), confirm: { _ in self.approvals += 1; return true })
    }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        file = PermitFile(directory: root.appending(path: "vault"))
        let db = PermitConnection(alias: "demo", target: ConnectionTarget(kind: .postgresql, address: "localhost:5432",
            resource: "sample", account: "reader"), credentialID: UUID())
        let cache = PermitConnection(alias: "cache", target: ConnectionTarget(kind: .mysql, address: "localhost",
            resource: "0", account: "default"), credentialID: UUID())
        registry.connections = [db, cache]
        for connection in registry.connections {
            registry.grants.append(PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision,
                operation: .program, purpose: "program", source: "fixture",
                expiresAt: .now.addingTimeInterval(600), grantedAt: .now.addingTimeInterval(-1)))
        }
        registry = try file.save(registry)
        try """
        db:
          url: jdbc:postgresql://LOCALHOST/sample?sslmode=require
          user: reader
        """.write(to: root.appending(path: "app.yml"), atomically: true, encoding: .utf8)
        try #"{"cache":{"host":"localhost","port":3306,"index":0,"user":"default"}}"#
            .write(to: root.appending(path: "config.json"), atomically: true, encoding: .utf8)
        request = ProgramRequest(directory: root.path, sources: [
            ProgramSource(kind: .postgresql, config: "app.yml", accountKey: "db.user", passwordEnv: "DB_PASSWORD",
                          urlKey: "db.url"),
            ProgramSource(kind: .mysql, config: "config.json", accountKey: "cache.user", passwordEnv: "CACHE_PASSWORD",
                          hostKey: "cache.host", portKey: "cache.port", resourceKey: "cache.index")
        ], command: ["/usr/bin/true"])
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func denied(_ code: String, using launch: ProgramLaunch? = nil) {
        XCTAssertThrowsError(try (launch ?? runner).perform(request) { _, _ in
            XCTFail("Unexpected spawn"); return 1
        }) { XCTAssertEqual(($0 as? DatabaseReadError)?.code, code) }
    }

    private func localSource(_ host: String = "localhost") throws -> ProgramSource {
        try "REDIS_HOST=\(host)\n".write(to: root.appending(path: ".env"), atomically: true, encoding: .utf8)
        return ProgramSource(kind: .redis, config: ".env", hostKey: "REDIS_HOST")
    }

    func testRegisteredSourcesUseDesktopTargetsOnlyAfterConfirmation() throws {
        let sources = [ProgramSource(kind: .postgresql, connection: "demo", envPrefix: "KOMO_LEFT"),
                       ProgramSource(kind: .mysql, connection: "cache", envPrefix: "KOMO_RIGHT")]
        var input = ProgramRequest(directory: root.path, sources: sources)
        let decoded = try ProgramRequest.decode(JSONEncoder().encode(input), launch: false)
        XCTAssertEqual(sources[1].kind, .mysql)
        let ready = try runner.perform(decoded)
        XCTAssertEqual(Set(ready.keys), ["decision", "count"])
        XCTAssertEqual(ready["count"] as? Int, 2)
        XCTAssertEqual(approvals + reads, 0)
        input.command = ["/usr/bin/true"]
        request = input
        denied("launch_not_confirmed", using: ProgramLaunch(database: runner.database, confirm: { _ in false }))
        XCTAssertEqual(reads, 0)
        let result = try runner.perform(input) { review, env in
            XCTAssertTrue(review.mappings[0].contains("注入连接资料和密码"))
            XCTAssertTrue(review.mappings[1].contains("KOMO_RIGHT_PASSWORD"))
            XCTAssertEqual(env.count, 10)
            XCTAssertEqual(env["KOMO_LEFT_HOST"], "localhost")
            XCTAssertEqual(env["KOMO_LEFT_PORT"], "5432")
            XCTAssertEqual(env["KOMO_LEFT_DATABASE"], "sample")
            XCTAssertEqual(env["KOMO_LEFT_USER"], "reader")
            XCTAssertEqual(env["KOMO_LEFT_PASSWORD"], self.registry.connections[0].credentialID?.uuidString)
            XCTAssertEqual(env["KOMO_RIGHT_DATABASE"], "0")
            XCTAssertEqual(env["KOMO_RIGHT_PORT"], "3306")
            XCTAssertEqual(env["KOMO_RIGHT_PASSWORD"], self.registry.connections[1].credentialID?.uuidString)
            return 42
        }
        XCTAssertEqual(approvals, 1)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(Set(result.keys), ["decision", "pid"])
    }

    func testRegisteredTargetPreflightAndLaunchViaMCPAndIPC() throws {
        registry.connections[0].target = ConnectionTarget(kind: .sqlServer, address: "[::1]:1444", resource: "fixture", account: "reader")
        registry = try file.save(registry)
        let store = try XCTUnwrap(file)
        let client = PermitServiceClient(directory: root.appending(path: "sock").path)
        let service = try PermitService(directory: client.directory, program: { input in
            let database = DatabaseRead(file: store, credentialExists: { _ in true }, readCredential: { _ in "fake-key" })
            return try ProgramLaunch(database: database, confirm: { _ in true }).perform(input) { _, env in
                XCTAssertEqual(env["KOMO_SOURCE_HOST"], "::1")
                XCTAssertEqual(env["KOMO_SOURCE_PORT"], "1444")
                XCTAssertEqual(env["KOMO_SOURCE_PASSWORD"], "fake-key")
                return 42
            }
        })
        defer { withExtendedLifetime(service) {} }
        for tool in ["program_check", "program_run"] {
            var args: [String: Any] = ["directory": root.path, "sources": [
                ["kind": "sqlServer", "connection": "demo", "envPrefix": "KOMO_SOURCE"]]]
            if tool == "program_run" { args["command"] = ["/usr/bin/true"] }
            let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1,
                "method": "tools/call", "params": ["name": tool, "arguments": args]])
            let reply = KomoMCP.respond(data, runQuery: client.databaseRead, program: client.program)
            let result = try XCTUnwrap(reply?["result"] as? [String: Any])
            let payload = try XCTUnwrap(result["structuredContent"] as? [String: Any])
            XCTAssertEqual(payload["decision"] as? String, "allowed")
            XCTAssertEqual(Set(payload.keys), ["decision", tool == "program_run" ? "pid" : "count"])
            let text = String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
            for value in ["demo", "KOMO_SOURCE", "1444", "::1", "reader", "fixture", "fake-key"] {
                XCTAssertFalse(text.contains(value))
            }
        }
    }

    func testRegistrationNeverFallsBackOrOverwritesOtherVariables() throws {
        var source = ProgramSource(kind: .postgresql, connection: "demo", envPrefix: "KOMO_LEFT")
        let command = ["/usr/bin/true"]
        func reject(_ sources: [ProgramSource], _ code: String = "invalid_request") {
            request = ProgramRequest(directory: root.path, sources: sources, command: command)
            denied(code)
        }
        reject([source, source])
        var legacy = ProgramSource(kind: .postgresql, config: "app.yml", accountKey: "db.user", passwordEnv: "KOMO_LEFT_PASSWORD", urlKey: "db.url")
        reject([source, legacy])
        legacy.envPrefix = "KOMO_OTHER"
        legacy.connection = "demo"
        reject([legacy])
        reject([ProgramSource(kind: .mysql, connection: "demo", envPrefix: "KOMO_LEFT")], "target_not_found")
        reject([ProgramSource(kind: .postgresql, connection: "missing", envPrefix: "KOMO_LEFT")], "target_not_found")
        reject([ProgramSource(kind: .mysql, envPrefix: "KOMO_LEFT")])
        for prefix in ["", "DYLD_IMAGE", "KOMO_X=", "KOMO_X\n", "KOMO_"] {
            source.envPrefix = prefix
            reject([source])
        }
        source.envPrefix = "KOMO_LEFT"
        source.purpose = "wrong"
        reject([source], "no_valid_grant")
        XCTAssertEqual(approvals + reads, 0)
    }

    func testRegisteredSourceRechecksGrantAfterPrompt() throws {
        request = ProgramRequest(directory: root.path, sources: [
            ProgramSource(kind: .postgresql, connection: "demo", envPrefix: "KOMO_DB")
        ], command: ["/usr/bin/true"])
        denied("paused", using: ProgramLaunch(database: runner.database, confirm: { _ in
            self.registry.grants[0].pausedAt = .now
            _ = try? self.file.save(self.registry)
            return true
        }))
        XCTAssertEqual(reads, 0)
    }

    func testRedisOnlyNeverReadsConfigGrantSecretsOrStartsProcess() throws {
        let sources = [ProgramSource(kind: .redis),
                       ProgramSource(kind: .redis, config: "missing.yml", passwordEnv: "CACHE_PASSWORD"),
                       ProgramSource(kind: .redis, connection: "missing", envPrefix: "KOMO_CACHE")]
        let missing = PermitFile(directory: root.appending(path: "never-created"))
        let database = DatabaseRead(file: missing, credentialExists: { _ in XCTFail(); return false },
                                    readCredential: { _ in XCTFail(); return "" })
        let launch = ProgramLaunch(database: database, confirm: { _ in XCTFail(); return false })
        let runs = ProgramRuns(directory: root.appending(path: "unused"))
        for command in [nil, ["/usr/bin/true"]] {
            let input = ProgramRequest(directory: root.path, sources: sources, command: command)
            let result = try runs.run(input, launch: launch)
            XCTAssertEqual(result["launchLocally"] as? Bool, true)
            XCTAssertNil(result["pid"])
            XCTAssertNil(result["executionId"])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "unused").path))
    }

    func testLegacyRedisProgramGrantIsHistoricalAndNeverInjectsCredentials() throws {
        let redis = PermitConnection(alias: "old-cache", target: ConnectionTarget(kind: .redis,
            address: "example.invalid:6379", resource: "0", account: "default"), credentialID: UUID())
        let old = PermitGrant(connectionID: redis.id, targetRevision: redis.targetRevision, operation: .program,
            purpose: "program", source: "fixture", expiresAt: .now.addingTimeInterval(600),
            grantedAt: .now.addingTimeInterval(-1))
        registry.connections.append(redis)
        registry.grants.append(old)
        registry = try file.save(registry)
        let loaded = try file.load()
        let grant = try XCTUnwrap(loaded.grants.first { $0.id == old.id })
        XCTAssertFalse(grant.isCurrent(for: redis, at: .now))
        XCTAssertEqual(loaded.decision(for: grant.request(for: redis.alias), at: .now) { _ in
            XCTFail("No Redis credential lookup expected")
            return true
        }, .wrongOperation)
        request.sources[1] = ProgramSource(kind: .redis, connection: redis.alias, envPrefix: "KOMO_CACHE")
        _ = try runner.perform(request) { review, env in
            XCTAssertEqual(review.mappings.count, 1)
            XCTAssertEqual(Set(env.keys), ["DB_PASSWORD"])
            return 12
        }
        XCTAssertEqual(reads, 1)
    }

    func testMixedRedisIgnoredBeforeConfigAndTrustWithoutMaskingOtherGrants() throws {
        let db = request.sources[0]
        let redis = ProgramSource(kind: .redis, config: "missing", passwordEnv: "DB_PASSWORD")
        let registered = ProgramSource(kind: .redis, connection: "cache", envPrefix: "KOMO_CACHE")
        let command = ["/usr/bin/true"]
        request = ProgramRequest(directory: root.path, sources: [redis, db], command: command, access: [.readWrite, .readOnly])
        denied("launch_not_confirmed", using: ProgramLaunch(database: runner.database, confirm: { _ in false }))
        XCTAssertEqual(reads, 0)
        for sources in [[redis, db], [db], [registered, db, redis]] {
            request.sources = sources
            request.access = sources.map { $0.kind == .redis ? .readWrite : .readOnly }
            _ = try runner.perform(request) { review, env in
                XCTAssertEqual(review.mappings.count, 1)
                XCTAssertTrue(review.mappings[0].contains("声明只读"))
                XCTAssertEqual(Set(env.keys), ["DB_PASSWORD"])
                return 12
            }
        }
        XCTAssertEqual(approvals, 1)
        XCTAssertEqual(reads, 3)
        registry.grants[0].pausedAt = .now
        registry = try file.save(registry)
        denied("paused")
        request.command = nil
        request.access = nil
        XCTAssertThrowsError(try runner.perform(request)) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.checks, [.projectRedis, .paused, .projectRedis])
        }
        XCTAssertEqual(reads, 3)
    }

    func testRedisHasNoEffectOnIdempotency() throws {
        request.idempotencyKey = "redis-ignore"
        let runs = ProgramRuns(directory: root.appending(path: "runs"))
        let original = try runs.run(request, launch: runner)
        request.sources.append(ProgramSource(kind: .redis, config: "unavailable.yml"))
        let replay = try runs.run(request, launch: runner)
        XCTAssertEqual(replay["replayed"] as? Bool, true)
        XCTAssertEqual(replay["executionId"] as? String, original["executionId"] as? String)
        XCTAssertEqual(reads, 2)
    }

    func testMissingPasswordForRelationalSourceStillRejected() throws {
        for kind in [ConnectionKind.postgresql, .sqlServer, .mysql] {
            request = ProgramRequest(directory: root.path, sources: [try localSource(),
                ProgramSource(kind: kind, config: ".env", hostKey: "HOST")])
            denied("invalid_request")
        }
        XCTAssertEqual(approvals + reads, 0)
    }

    func testMCPForwardsPasswordlessSourceAndReturnsExplicitLocalLaunch() throws {
        let client = PermitServiceClient(directory: root.appending(path: "sock").path)
        let testFile = try XCTUnwrap(file)
        let service = try PermitService(directory: client.directory, program: { input in
            let database = DatabaseRead(file: testFile, credentialExists: { _ in false },
                                        readCredential: { _ in throw DatabaseReadError("unexpected_credential") })
            return try ProgramLaunch(database: database, confirm: { _ in false }).perform(input) { _, _ in
                XCTFail("no app process"); return 1
            }
        })
        defer { withExtendedLifetime(service) {} }
        let source = try localSource()
        for tool in ["program_check", "program_run"] {
            let input = ProgramRequest(directory: root.path, sources: [source],
                                       command: tool == "program_run" ? ["/usr/bin/true"] : nil)
            let args = try JSONSerialization.jsonObject(with: JSONEncoder().encode(input))
            let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1,
                "method": "tools/call", "params": ["name": tool, "arguments": args]])
            let reply = KomoMCP.respond(data, runQuery: client.databaseRead, program: client.program)
            let result = try XCTUnwrap((reply?["result"] as? [String: Any])?["structuredContent"] as? [String: Any])
            XCTAssertEqual(result["launchLocally"] as? Bool, true)
            XCTAssertEqual(result["ignoredRedisCount"] as? Int, 1)
            XCTAssertEqual(result["count"] as? Int, 0)
        }
    }

    func testProgramHasSeparateControlsAndPauseState() {
        for kind in ConnectionKind.allCases {
            XCTAssertEqual(kind.directOperations, kind == .redis ? [.read, .write] : [.read, .write, .ddl])
            XCTAssertEqual(kind.operations, kind == .redis ? kind.directOperations : kind.directOperations + [.program])
        }
        var direct = registry.grants[0]
        direct.id = UUID()
        direct.operation = .read
        var program = registry.grants[0]
        program.pausedAt = .now
        let status = ConnectionVisualStatus.active
        XCTAssertEqual(status.connectionBadge(for: [direct, program]), .active)
        XCTAssertEqual(status.capabilityBadge(for: [program]), .grantsPaused)
        XCTAssertEqual(status.capabilityBadge(for: [direct]), .active)
        direct.pausedAt = .now
        XCTAssertEqual(status.connectionBadge(for: [direct, program]), .grantsPaused)
    }

    func testProgramIsIndependentForAllKindsAndDefaultsDoNotCross() throws {
        for kind in ConnectionKind.allCases { XCTAssertEqual(kind.operations.contains(.program), kind != .redis) }
        for operation in PermitOperation.allCases {
            let input = Data("{\"connection\":\"demo\",\"operation\":\"\(operation.rawValue)\"}".utf8)
            let permit = try JSONDecoder().decode(PermitRequest.self, from: input)
            XCTAssertEqual(permit.purpose, operation == .program ? "program" : "check")
            XCTAssertEqual(registry.decision(for: permit, at: .now) { _ in true },
                           operation == .program ? .allowed : .noGrant)
            if operation == .program { continue }
            registry.grants[0].operation = operation
            registry = try file.save(registry)
            denied("no_valid_grant")
            registry.grants[0].operation = .program
        }
        XCTAssertEqual(reads + approvals, 0)
    }

    func testPreflightNeverPromptsAndRelaunchRechecksWithoutAnotherPrompt() throws {
        let command = request.command
        request.command = nil
        XCTAssertEqual(try runner.perform(request)["count"] as? Int, 2)
        XCTAssertEqual(reads + approvals, 0)
        request.command = command
        denied("launch_not_confirmed", using: ProgramLaunch(database: runner.database, confirm: { _ in false }))
        XCTAssertEqual(reads, 0)
        for attempt in 1...2 {
            let result = try runner.perform(request) { review, env in
                XCTAssertEqual(review.command, command)
                XCTAssertEqual(review.mappings.count, 2)
                XCTAssertEqual(env["DB_PASSWORD"], self.registry.connections[0].credentialID?.uuidString)
                XCTAssertEqual(env["CACHE_PASSWORD"], self.registry.connections[1].credentialID?.uuidString)
                return 42
            }
            XCTAssertEqual(self.approvals, 1)
            XCTAssertEqual(self.reads, 2 * attempt)
            XCTAssertEqual(Set(result.keys), ["decision", "pid"])
        }
    }

    func testRememberedProgramIsBoundToScriptArgumentsAndCurrentGrants() throws {
        let script = root.appending(path: "main.py")
        try "original".write(to: script, atomically: true, encoding: .utf8)
        request.command = ["/usr/bin/true", "main.py", "report"]
        func run() throws { _ = try runner.perform(request) { _, _ in 1 } }
        try run()
        try run()
        XCTAssertEqual(approvals, 1)
        registry.grants[0].pausedAt = .now
        registry = try file.save(registry)
        denied("paused")
        registry.grants[0].pausedAt = nil
        registry = try file.save(registry)
        try run()
        XCTAssertEqual(approvals, 1)
        try "changed".write(to: script, atomically: true, encoding: .utf8)
        try run()
        XCTAssertEqual(approvals, 2)
        request.command?.append("--more")
        try run()
        XCTAssertEqual(approvals, 3)
        registry = try file.save(registry, resetting: [registry.grants[0].id])
        try run()
        XCTAssertEqual(approvals, 4)
        registry.grants[0].id = UUID()
        registry = try file.save(registry)
        try run()
        XCTAssertEqual(approvals, 5)
        registry.grants[1].revokedAt = .now
        registry = try file.save(registry)
        denied("no_valid_grant")
        XCTAssertEqual(approvals, 5)
    }

    func testLaterMissingGrantsAreNotMaskedByFirstFailure() throws {
        let summary = DatabaseReadError("paused", checks: [.paused, .ready, .grant, .projectRedis, .grant, .credential]).response
        XCTAssertEqual(summary["decision"] as? String, "paused")
        XCTAssertEqual(summary["grantReviewIndexes"] as? [Int], [2, 4])
        XCTAssertEqual(summary["otherBlockingIndexes"] as? [Int], [0, 5])
        let action = try XCTUnwrap(summary["nextAction"] as? String)
        for phrase in ["创建「程序授权」", "实际权限", "读写范围", "原请求", "program_check", "禁止启动"] {
            XCTAssertTrue(action.contains(phrase))
        }
    }

    func testOtherPreflightFailuresNeverSuggestNewProgramGrants() throws {
        let checks: [ProgramSourceCheck] = [.ready, .projectRedis, .disabled, .config, .missing, .ambiguous, .invalid, .credential, .paused]
        let summary = DatabaseReadError("capability_disabled", checks: checks).response
        XCTAssertEqual(summary["grantReviewIndexes"] as? [Int], [])
        XCTAssertEqual(summary["otherBlockingIndexes"] as? [Int], Array(2...8))
        XCTAssertFalse(try XCTUnwrap(summary["nextAction"] as? String).contains("创建"))
        XCTAssertTrue(checks.allSatisfy { !$0.nextAction.contains("创建") })
        XCTAssertNil(DatabaseReadError("no_valid_grant").response["grantReviewIndexes"])
    }

    func testPreflightReportsAllSourcesOverIPCWithoutDisclosingRegistration() throws {
        registry.grants[0].revokedAt = .now
        registry.grants[1].pausedAt = .now
        registry = try file.save(registry)
        let testFile = try XCTUnwrap(file)
        let client = PermitServiceClient(directory: root.appending(path: "sock").path)
        let service = try PermitService(directory: client.directory, program: { input in
            let database = DatabaseRead(file: testFile, credentialExists: { _ in true }, readCredential: { _ in
                XCTFail("preflight must not read secrets")
                return ""
            })
            return try ProgramLaunch(database: database, confirm: { _ in XCTFail("unexpected prompt"); return false })
                .perform(input) { _, _ in XCTFail("unexpected launch"); return 1 }
        })
        defer { withExtendedLifetime(service) {} }
        let check = ProgramRequest(directory: root.path, sources: request.sources + [try localSource()])
        let args = try JSONSerialization.jsonObject(with: JSONEncoder().encode(check))
        let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1,
            "method": "tools/call", "params": ["name": "program_check", "arguments": args]])
        let reply = KomoMCP.respond(data, runQuery: client.databaseRead, program: client.program)
        let result = try XCTUnwrap(reply?["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        let payload = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["decision", "stage", "sources", "nextAction", "grantReviewIndexes", "otherBlockingIndexes"])
        XCTAssertEqual(payload["stage"] as? String, "preflight")
        XCTAssertEqual(payload["grantReviewIndexes"] as? [Int], [0])
        XCTAssertEqual(payload["otherBlockingIndexes"] as? [Int], [1])
        XCTAssertTrue(try XCTUnwrap(payload["nextAction"] as? String).contains("保存授权"))
        XCTAssertEqual(payload["decision"] as? String, "no_valid_grant")
        let items = try XCTUnwrap(payload["sources"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["sourceIndex"] as? Int }, [0, 1, 2])
        XCTAssertEqual(items.compactMap { $0["status"] as? String }, ["no_valid_grant", "paused", "project_redis"])
        XCTAssertEqual(items.compactMap { ($0["nextAction"] as? String)?.contains("创建") }, [true, false, false])
        let text = String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
        for secret in [root.path, "demo", "cache", "localhost", "reader", "DB_PASSWORD", "app.yml", "sample"] {
            XCTAssertFalse(text.contains(secret))
        }
        registry.grants[0].revokedAt = nil
        registry.grants[1].pausedAt = nil
        registry = try file.save(registry)
        XCTAssertEqual(try client.program(check)["count"] as? Int, 2)
        registry.grants[1].pausedAt = .now
        registry = try file.save(registry)
        XCTAssertThrowsError(try client.program(request)) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.code, "paused")
            XCTAssertNil(($0 as? DatabaseReadError)?.response["sources"])
        }
    }

    func testPreflightDistinguishesConfigurationAndPermissionProblems() throws {
        var missing = request.sources[0]
        missing.connection = "different"
        missing.passwordEnv = "OTHER_PASSWORD"
        let invalid = ProgramSource(kind: .mysql, config: "absent.env", accountKey: "USER", passwordEnv: "ABSENT_PASSWORD", hostKey: "HOST")
        let check = ProgramRequest(directory: root.path, sources: request.sources + [missing, invalid])
        registry.connections[1].setEnabled(false, for: PermitCapability(operation: .program))
        registry = try file.save(registry)
        XCTAssertThrowsError(try runner.perform(check)) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.checks, [.ready, .disabled, .missing, .config])
        }
        let noSecret = DatabaseRead(file: file, credentialExists: { _ in false }, readCredential: { _ in
            XCTFail("unexpected password read"); return ""
        })
        XCTAssertThrowsError(try ProgramLaunch(database: noSecret).perform(check)) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.checks, [.credential, .disabled, .missing, .config])
        }
        var extra = registry.connections[0]
        extra.id = UUID()
        extra.alias = "another"
        registry.connections.append(extra)
        registry = try file.save(registry)
        XCTAssertThrowsError(try runner.perform(check)) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.checks, [.ambiguous, .disabled, .missing, .config])
        }
        XCTAssertEqual(reads + approvals, 0)
    }

    func testPreflightCoversAllSixteenSourcesAndDoesNotGuessPurpose() throws {
        let sources = (0..<16).map { index in
            var source = request.sources[0]
            source.passwordEnv = "FIXTURE_\(index)_PASSWORD"
            return source
        }
        let check = ProgramRequest(directory: root.path, sources: sources, purpose: "fixture-scope")
        XCTAssertThrowsError(try runner.perform(check)) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.checks, Array(repeating: .grant, count: 16))
        }
        registry.grants[0].purpose = "fixture-scope"
        registry = try file.save(registry)
        XCTAssertEqual(try runner.perform(check)["count"] as? Int, 16)
        XCTAssertEqual(reads + approvals, 0)
    }

    func testPreflightRejectsMalformedSourceDecisions() throws {
        let client = PermitServiceClient(directory: root.appending(path: "sock").path)
        let service = try PermitService(directory: client.directory, program: { input in
            ["decision": "no_valid_grant", "sourceDecisions": ["no_valid_grant", input.purpose ?? ""]]
        })
        defer { withExtendedLifetime(service) {} }
        let check = ProgramRequest(directory: root.path, sources: request.sources, purpose: "untrusted-value")
        XCTAssertThrowsError(try client.program(check)) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.code, "service_unavailable")
        }
    }

    func testSecondSourceFailsClosedBeforeReadingAnyPassword() throws {
        request.purpose = "check"
        denied("no_valid_grant")
        request.purpose = nil
        registry.grants[1].pausedAt = .now
        registry = try file.save(registry)
        denied("paused")
        registry.grants[1].pausedAt = nil
        registry.grants[1].revokedAt = .now
        registry = try file.save(registry)
        denied("no_valid_grant")
        registry.grants[1].revokedAt = nil
        registry.grants[1].expiresAt = .now
        registry = try file.save(registry)
        denied("no_valid_grant")
        XCTAssertEqual(reads + approvals, 0)
    }

    func testRechecksAfterPromptAndCredentialLookup() throws {
        let paused = ProgramLaunch(database: runner.database, confirm: { _ in
            self.registry.setAllPaused(true)
            self.registry = try! self.file.save(self.registry)
            return true
        })
        denied("paused", using: paused)
        XCTAssertEqual(reads, 0)
        registry.setAllPaused(false)
        registry = try file.save(registry)
        let changed = DatabaseRead(file: file, credentialExists: { _ in true }, readCredential: { id in
            if id == self.registry.connections[1].credentialID {
                self.registry.connections[0].credentialID = UUID()
                self.registry = try self.file.save(self.registry)
            }
            return "fixture"
        })
        denied("target_changed", using: ProgramLaunch(database: changed, confirm: { _ in true }))
    }

    func testRejectsDifferentTargetsAndAmbiguousAliases() throws {
        let path = root.appending(path: "app.yml")
        for url in ["mysql://localhost/sample", "postgresql://name:info@localhost/sample",
                    "postgresql://localhost/sample?password=invalid", "postgresql://localhost/\u{24}{DB}"] {
            try "db:\n  url: \(url)\n  user: reader".write(to: path, atomically: true, encoding: .utf8)
            denied("invalid_target_config")
        }
        for (host, db, user) in [("localhost:1234","sample","reader"),("other","sample","reader"),
                                 ("localhost","other","reader"),("localhost","sample","other")] {
            try "db:\n  url: postgresql://\(host)/\(db)\n  user: \(user)".write(to: path, atomically: true, encoding: .utf8)
            denied("target_not_found")
        }
        try "db:\n  url: postgresql://localhost/sample\n  user: reader".write(to: path, atomically: true, encoding: .utf8)
        var extra = registry.connections[0]
        extra.id = UUID()
        extra.alias = "another"
        registry.connections.append(extra)
        registry = try file.save(registry)
        denied("ambiguous_target")
        XCTAssertEqual(reads + approvals, 0)
    }

    func testMCPAndIPCExposeNoEnvironmentOrOutput() throws {
        let client = PermitServiceClient(directory: root.appending(path: "sock").path)
        let args = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request!)) as! [String: Any]
        func call(_ tool: String, _ args: [String: Any]) throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: ["jsonrpc":"2.0", "id":1,
                "method":"tools/call", "params":["name":tool, "arguments":args]])
            let reply = KomoMCP.respond(data, runQuery: client.databaseRead, probe: client.probe, program: client.program)
            return try XCTUnwrap((reply?["result"] as? [String: Any])?["structuredContent"] as? [String: Any])
        }
        XCTAssertEqual(try call("program_run", args)["decision"] as? String, "service_unavailable")
        let service = try PermitService(directory: client.directory, program: { request in
            if request.command == nil { return ["decision":"allowed", "count":2] }
            return ["decision":"allowed","pid":1234,"stdout":"hidden","env":["PASS":"hidden"]]
        }, probe: { _, purpose in ["decision": "allowed", "connected": purpose == "check"] },
            read: { request, _ in ["decision":request.purpose == "check" ? "allowed" : "no_valid_grant"] })
        defer { withExtendedLifetime(service) {} }
        XCTAssertEqual(Set(try call("program_run", args).keys), ["decision", "pid"])
        XCTAssertEqual(try call("program_check", args)["decision"] as? String, "invalid_request")
        var check = args
        check["command"] = nil
        XCTAssertEqual(try call("program_check", check)["count"] as? Int, 2)
        check["password"] = "unaccepted"
        XCTAssertEqual(try call("program_check", check)["decision"] as? String, "invalid_request")
        XCTAssertEqual(try call("database_read", ["connection":"fixture","sql":"SELECT 1"])["decision"] as? String, "allowed")
        XCTAssertEqual(try call("database_probe", ["connection":"fixture"])["connected"] as? Bool, true)
    }

    func testChildReceivesOnlyDeclaredVariablesForMixedModes() throws {
        let script = root.appending(path: "mixed.sh")
        try """
        set -e
        test "$KOMO_ORIGIN_HOST" = localhost
        test "$KOMO_ORIGIN_PORT" = 5432
        test "$KOMO_ORIGIN_USER" = reader
        test "$KOMO_ORIGIN_DATABASE" = sample
        test -n "$KOMO_ORIGIN_PASSWORD"
        test -n "$CACHE_PASSWORD"
        test -z "$CACHE_HOST"
        test -z "$DB_PASSWORD"
        touch verified
        """.write(to: script, atomically: true, encoding: .utf8)
        let input = ProgramRequest(directory: root.path, sources: [
            ProgramSource(kind: .postgresql, connection: "demo", envPrefix: "KOMO_ORIGIN"),
            request.sources[1], try localSource()
        ], command: ["/bin/sh", script.path])
        let result = try runner.perform(input)
        XCTAssertNotNil(result["pid"])
        let marker = root.appending(path: "verified").path
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker) { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker))
        XCTAssertEqual(reads, 2)
    }

    func testProgramRunsWithOnlyRequestedSyntheticSecrets() throws {
        let script = root.appending(path: "check.sh")
        try """
        test -n "$DB_PASSWORD" && test -n "$CACHE_PASSWORD" && test "$CACHE_PASSWORD" != "$DB_PASSWORD" && touch ok
        """.write(to: script, atomically: true, encoding: .utf8)
        request.command = ["/bin/sh", script.path]
        let result = try runner.perform(request)
        XCTAssertNotNil(result["pid"])
        let path = root.appending(path: "ok").path
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: path) { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testRejectsInvalidLaunchParametersAndConfigEscapes() throws {
        let one = request.sources[0]
        request = ProgramRequest(directory: root.path, sources: [one, one], command: ["/usr/bin/true"])
        denied("invalid_request")
        request = ProgramRequest(directory: root.path, sources: [one], command: ["relative"])
        denied("invalid_request")
        let outside = root.deletingLastPathComponent().appending(path: UUID().uuidString + ".env")
        defer { try? FileManager.default.removeItem(at: outside) }
        try "USER=reader\nURL=postgresql://localhost/sample".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appending(path: ".env"), withDestinationURL: outside)
        for env in ["PATH", "DYLD_TEST_PASSWORD", "DB_PASSWORD=other", "DB_PASSWORD"] {
            let value = ProgramSource(kind: .postgresql, config: ".env", accountKey: "USER",
                                      passwordEnv: env, urlKey: "URL")
            request = ProgramRequest(directory: root.path, sources: [value], command: ["/usr/bin/true"])
            denied(env == "DB_PASSWORD" ? "invalid_target_config" : "invalid_request")
        }
        XCTAssertEqual(reads + approvals, 0)
    }

    func testConfigChangeDuringConfirmationStopsBeforeReadingPassword() throws {
        let launch = ProgramLaunch(database: runner.database, confirm: { _ in
            try! "db:\n  user: reader\n  url: postgresql://other/sample".write(
                to: self.root.appending(path: "app.yml"), atomically: true, encoding: .utf8)
            return true
        })
        denied("target_not_found", using: launch)
        XCTAssertEqual(reads, 0)
    }

    func testNoSpawnWhenOneCredentialIsUnavailable() {
        let database = DatabaseRead(file: file, credentialExists: { _ in true }, readCredential: { id in
            if id == self.registry.connections[1].credentialID { throw DatabaseReadError("sensitive_driver_error") }
            return "fixture"
        })
        denied("credential_unavailable", using: ProgramLaunch(database: database, confirm: { _ in true }))
    }

    func testExplicitSourcePurposeAndEnvironmentFile() throws {
        registry.grants[0].purpose = "special"
        registry = try file.save(registry)
        try "HOST=localhost\nDB=sample\nUSER=reader\n".write(to: root.appending(path: ".env"),
                                                               atomically: true, encoding: .utf8)
        let source = ProgramSource(kind: .postgresql, config: ".env", accountKey: "USER",
                                   passwordEnv: "DB_PASSWORD", hostKey: "HOST", resourceKey: "DB", purpose: "special")
        let check = ProgramRequest(directory: root.path, sources: [source, request.sources[1]])
        XCTAssertEqual(try runner.perform(check)["count"] as? Int, 2)
        XCTAssertEqual(reads + approvals, 0)
    }

    func testPropertiesAndSQLServerTarget() throws {
        let source = ProgramSource(kind: .sqlServer, config: "app.properties", accountKey: "db.user",
                                   passwordEnv: "DB_PASSWORD", urlKey: "db.url")
        try "db.user=reader\ndb.url=jdbc:sqlserver://localhost;databaseName=sample;encrypt=true"
            .write(to: root.appending(path: "app.properties"), atomically: true, encoding: .utf8)
        let target = try source.target(in: root.resolvingSymlinksInPath())
        XCTAssertTrue(target.matchesProgram(ConnectionTarget(kind: .sqlServer, address: "localhost:1433",
                                                            resource: "sample", account: "reader")))
    }


    @MainActor
    func testConfirmationDefaultsToCancelAndExplainsAccountPermissions() async throws {
        _ = NSApplication.shared
        let review = ProgramLaunch.Review(command: ["/example/runtime", "example"],
                                          directory: "/example/project", mappings: ["demo → DB_PASSWORD"])
        let alert = ProgramConfirmation.makeAlert(review)
        XCTAssertEqual(alert.buttons.count, 2)
        XCTAssertEqual(alert.buttons[0].title, "取消")
        XCTAssertEqual(alert.buttons[0].keyEquivalent, "\r")
        XCTAssertTrue(alert.buttons[1].keyEquivalent.isEmpty)
        XCTAssertTrue(alert.informativeText.contains("数据库账号"))
        let details = try XCTUnwrap((alert.accessoryView as? NSScrollView)?.documentView as? NSTextView)
        for text in review.command + [review.directory] + review.mappings {
            XCTAssertTrue(details.string.contains(text))
        }
    }

    func testProgramIsIndependentOfDirectOperationSwitches() throws {
        for operation in [PermitOperation.read, .write, .ddl] {
            registry.connections[0].setEnabled(false, for: PermitCapability(operation: operation))
        }
        registry = try file.save(registry)
        request.command = nil
        XCTAssertEqual(try runner.perform(request)["count"] as? Int, 2)
        registry.connections[0].setEnabled(false, for: PermitCapability(operation: .program))
        registry = try file.save(registry)
        denied("capability_disabled")
        XCTAssertEqual(reads + approvals, 0)
    }
}

extension ProgramLaunchTests {
    private func projectFixture() throws {
        try FileManager.default.createSymbolicLink(atPath: root.path + "/python3", withDestinationPath: "/usr/bin/true")
        try "first".write(to: root.appending(path: "a.py"), atomically: true, encoding: .utf8)
        request.command = [root.path + "/python3", "a.py"]
        request.access = [.readOnly, .readWrite]
        request.sessionID = UUID()
    }

    func testDirectoryConfirmedOnceAcrossNewFilesEditsBatchesAndSessions() throws {
        try projectFixture()
        func run() throws {
            _ = try runner.perform(request) { review, _ in
                XCTAssertTrue(review.project?.contains("新增或修改") == true)
                return 1
            }
        }
        try run()
        try "edited".write(to: root.appending(path: "a.py"), atomically: true, encoding: .utf8)
        try run()
        try FileManager.default.createDirectory(at: root.appending(path: "scripts"), withIntermediateDirectories: false)
        let script = root.appending(path: "scripts/b.py")
        try "new".write(to: script, atomically: true, encoding: .utf8)
        request.command = [root.path + "/python3", script.path, "--batch", "Batch-12", "--sha256", String(repeating: "a", count: 64)]
        request.sessionID = UUID()
        request.idempotencyKey = "next-run"
        request.purpose = "program"
        try run()
        request.command = [root.path + "/python3", "scripts/b.py", "--batch=Batch-13", "--sha256=" + String(repeating: "b", count: 64)]
        try run()
        XCTAssertEqual(approvals, 1)
        XCTAssertEqual(reads, 8)
        registry.grants[0].pausedAt = .now
        registry = try file.save(registry)
        denied("paused")
        XCTAssertEqual(reads, 8)
        registry.grants[0].pausedAt = nil
        registry = try file.save(registry)
        request.access = [.readWrite, .readWrite]
        try run()
        XCTAssertEqual(approvals, 2)
        registry = try file.save(registry, resetting: [registry.grants[0].id])
        try run()
        XCTAssertEqual(approvals, 3)
    }

    func testDirectoryScopeRejectsEscapesInlineCodeAndMalformedBatches() throws {
        try projectFixture()
        let python = root.path + "/python3"
        try FileManager.default.createSymbolicLink(atPath: root.path + "/escape.py", withDestinationPath: "/usr/bin/true")
        for args in [["escape.py"], ["../a.py"], ["a.py", "--batch", "../other"], ["a.py", "--sha256", "short"],
                     ["a.py", "--out=/outside"], ["a.py", "--exec=run"], ["a.py", "foo;bar"]] {
            request.command = [python] + args
            denied("invalid_project_scope")
        }
        request.command = [python, "-c", "inline"]
        denied("invalid_request")
        XCTAssertEqual(approvals + reads, 0)
    }

    func testOnlyOneSessionAndOnceAreOptional() throws {
        try projectFixture()
        var count = 0
        var mode = ProgramLaunch.Mode.session
        let launch = ProgramLaunch(database: runner.database, choose: { _ in count += 1; return mode })
        func run() throws { _ = try launch.perform(request) { _, _ in 1 } }
        try run()
        try run()
        XCTAssertEqual(count, 1)
        request.sessionID = UUID()
        mode = .once
        try run()
        try run()
        XCTAssertEqual(count, 3)
    }

    func testJournalPendingReplayCancellationAndUnknownAfterRestart() throws {
        request.idempotencyKey = "fixture-wait"
        let dir = root.appending(path: "runs")
        let runs = ProgramRuns(directory: dir)
        let launch = ProgramLaunch(database: runner.database, choose: { _ in
            do {
                let pending = try runs.run(self.request, launch: self.runner)
                XCTAssertEqual(pending["replayed"] as? Bool, true)
                XCTAssertEqual(pending["status"] as? String, "waiting")
                let old = try ProgramRuns(directory: dir).query(.lookup("fixture-wait"))
                XCTAssertEqual(old["status"] as? String, "unknown")
                let id = try XCTUnwrap((pending["executionId"] as? String).flatMap(UUID.init(uuidString:)))
                _ = try runs.query(.cancel(id))
            } catch { XCTFail("query failed \(error)") }
            return .grant
        })
        let cancelled = try runs.run(request, launch: launch)
        XCTAssertEqual(cancelled["status"] as? String, "cancelled")
        XCTAssertEqual(reads, 0)
        XCTAssertNil(cancelled["pid"])
    }

    func testJournalStatusReplayConflictAndRedactedHistoryOverIPC() throws {
        let dir = root.appending(path: "runs")
        let runs = ProgramRuns(directory: dir)
        request.idempotencyKey = "fixture-001"
        let first = try runs.run(request, launch: runner)
        let id = try XCTUnwrap(first["executionId"] as? String)
        let client = PermitServiceClient(directory: root.appending(path: "service").path)
        let service = try PermitService(directory: client.directory, programQuery: { query in
            try runs.query(query).merging(["stdout":"not-for-mcp"]) { old, _ in old }
        })
        defer { withExtendedLifetime(service) {} }
        func call(_ tool: String, _ args: [String: Any]) throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: ["jsonrpc":"2.0", "id":1,
                "method":"tools/call", "params":["name":tool, "arguments":args]])
            let reply = KomoMCP.respond(data, runQuery: client.databaseRead, probe: client.probe, programQuery: client.programQuery)
            return try XCTUnwrap((reply?["result"] as? [String: Any])?["structuredContent"] as? [String: Any])
        }
        for _ in 0..<100 {
            if try runs.query(.lookup("fixture-001"))["status"] as? String != "running" { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        let status = try call("program_status", ["executionId":id])
        XCTAssertNil(status["stdout"])
        XCTAssertEqual(status["status"] as? String, "succeeded")
        XCTAssertEqual(try call("program_status", ["idempotencyKey":"fixture-001"])["executionId"] as? String, id)
        XCTAssertEqual(try call("program_history", ["limit":0])["decision"] as? String, "invalid_request")
        let history = try call("program_history", [:])["executions"] as? [[String: Any]]
        XCTAssertEqual(history?.count, 1)
        let stored = try String(contentsOf: dir.appending(path: "runs.json"), encoding: .utf8)
        for text in [root.path, "fixture-001", "PASSWORD", "/usr/bin/true"] { XCTAssertFalse(stored.contains(text)) }
        let restarted = ProgramRuns(directory: dir)
        request.sessionID = UUID()
        let replay = try restarted.run(request, launch: runner)
        XCTAssertEqual(replay["replayed"] as? Bool, true)
        XCTAssertEqual(replay["executionId"] as? String, id)
        request.command = ["/usr/bin/false"]
        XCTAssertThrowsError(try restarted.run(request, launch: runner)) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.code, "idempotency_conflict")
        }
        XCTAssertEqual(reads, 2)
    }

    func testCancelOnlyTheTrackedChild() throws {
        let runs = ProgramRuns(directory: root.appending(path: "runs"))
        request.command = ["/bin/sleep", "8"]
        let result = try runs.run(request, launch: runner)
        let id = try XCTUnwrap((result["executionId"] as? String).flatMap(UUID.init(uuidString:)))
        _ = try runs.query(.cancel(id))
        for _ in 0..<100 {
            if try runs.query(.status(id))["status"] as? String == "cancelled" { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(try runs.query(.status(id))["status"] as? String, "cancelled")
    }
}

extension ProgramLaunchTests {
    @MainActor
    func testProjectDialogDefaultsToPersistentDirectoryTrust() async throws {
        _ = NSApplication.shared
        let review = ProgramLaunch.Review(command: ["/demo/python3", "task.py"], directory: "/demo/project",
            mappings: ["demo"], project: "含子目录", sessionAvailable: true)
        let alert = ProgramConfirmation.makeAlert(review)
        let modes = ProgramConfirmation.addModes(to: alert, review: review)
        XCTAssertTrue(alert.messageText.contains("project"))
        XCTAssertTrue(alert.informativeText.contains("含子目录"))
        XCTAssertEqual(modes.numberOfItems, 3)
        XCTAssertEqual(modes.indexOfSelectedItem, ProgramLaunch.Mode.grant.rawValue)
        let stack = try XCTUnwrap(alert.accessoryView as? NSStackView)
        let scroll = try XCTUnwrap(stack.arrangedSubviews.first as? NSScrollView)
        XCTAssertTrue((scroll.documentView as? NSTextView)?.string.contains("/demo/project") == true)
        XCTAssertGreaterThan(stack.fittingSize.height, 250)
    }

    func testDirectoryTrustDoesNotFollowAnotherProjectOrRuntime() throws {
        try projectFixture()
        let first = try ProjectScope.identity(command: request.command!, root: root)
        let other = root.appending(path: "other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try "new".write(to: other.appending(path: "a.py"), atomically: true, encoding: .utf8)
        XCTAssertNotEqual(first, try ProjectScope.identity(command: request.command!, root: other))
        _ = try runner.perform(request) { _, _ in 1 }
        let second = root.path + "/python3.12"
        try FileManager.default.createSymbolicLink(atPath: second, withDestinationPath: "/usr/bin/false")
        request.command = [second, "a.py"]
        _ = try runner.perform(request) { _, _ in 1 }
        XCTAssertEqual(approvals, 2)
    }
}

extension ProgramLaunchTests {
    func testUpgradeBackfillsEncryptedFingerprintWithoutPromptOrInventedDate() throws {
        try projectFixture()
        _ = try runner.perform(request) { _, _ in 1 }
        var old = try file.load()
        let originalDigests = old.grants.map(\.confirmedPrograms)
        // Recreate a 0.5.7 vault: only digest arrays, no display metadata.
        for index in old.grants.indices { old.grants[index].programDetails = nil }
        let magic = Data("KomoVault1".utf8)
        let payload = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: payload, as: UTF8.self).contains("programDetails"))
        let sealed = try AES.GCM.seal(payload, using: file.keys.key(), authenticating: magic)
        let url = file.directory.appending(path: "registry.json")
        let bytes = magic + (try XCTUnwrap(sealed.combined))
        try bytes.write(to: url)
        try file.prepare()
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertTrue(try file.load().grants.allSatisfy { $0.unlabelledConfirmationCount == 1 && $0.trustedProjects.isEmpty })

        var check = request!
        check.command = nil
        check.access = nil
        _ = try runner.perform(check)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        request.sessionID = UUID()
        request.command?.append(contentsOf: ["--batch", "new-batch"])
        let noPrompt = ProgramLaunch(database: runner.database, choose: { _ in XCTFail("Unexpected confirmation"); return nil })
        _ = try noPrompt.perform(request) { _, _ in 2 }
        let updated = try file.load()
        XCTAssertEqual(updated.grants.map(\.confirmedPrograms), originalDigests)
        for grant in updated.grants {
            let project = try XCTUnwrap(grant.trustedProjects.first)
            XCTAssertEqual(grant.unlabelledConfirmationCount, 0)
            XCTAssertEqual(project.directory, try request.validate().path)
            XCTAssertNil(project.firstConfirmed)
            XCTAssertNotNil(project.lastUsed)
            XCTAssertEqual(project.mode, "仅首次确认")
            XCTAssertNil(try Data(contentsOf: url).range(of: Data(project.directory.utf8)))
        }
        _ = try noPrompt.perform(request) { _, _ in 3 }
        XCTAssertNil(try file.load().grants[0].trustedProjects.first?.firstConfirmed)
        XCTAssertEqual(approvals, 1)
    }

    func testForgetOneProjectDoesNotClearOtherTrustOrAllowStaleRestore() throws {
        try projectFixture()
        let first = request!
        _ = try runner.perform(first) { _, _ in 11 }
        let other = root.appending(path: "second", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        for name in ["app.yml", "config.json", "a.py"] {
            try FileManager.default.copyItem(at: root.appending(path: name), to: other.appending(path: name))
        }
        request.directory = other.path
        _ = try runner.perform(request) { _, _ in 12 }
        XCTAssertEqual(approvals, 2)
        let stale = try file.load()
        let grant = stale.grants[0]
        XCTAssertEqual(grant.trustedProjects.count, 2)
        let project = try XCTUnwrap(grant.trustedProjects.first { $0.name != "second" })
        let detail = try XCTUnwrap(project.confirmations.first)
        XCTAssertNotNil(project.firstConfirmed)
        XCTAssertNotNil(project.lastUsed)
        let updated = try file.forgetProject(project, grantID: grant.id)
        XCTAssertTrue(updated.grants.allSatisfy { $0.trustedProjects.map(\.name) == ["second"] && !$0.isPaused && $0.revokedAt == nil })
        XCTAssertThrowsError(try file.recordProgramUse(detail, grants: Set(stale.grants.map(\.id))))
        XCTAssertThrowsError(try file.forgetProject(project, grantID: grant.id))
        XCTAssertThrowsError(try file.save(stale))
        var saved = updated
        ProgramTrustUpdate(directory: file.directory, registry: stale, indices: [0, 1]).apply(to: &saved)
        XCTAssertTrue(saved.grants.allSatisfy { $0.trustedProjects.map(\.name) == ["second"] })
        _ = try runner.perform(request) { _, _ in 13 }
        XCTAssertEqual(approvals, 2)
        _ = try runner.perform(first) { _, _ in 14 }
        XCTAssertEqual(approvals, 3)
        let reset = try file.save(saved, resetting: Set(saved.grants.map(\.id)))
        XCTAssertTrue(reset.grants.allSatisfy { $0.programDetails == nil && $0.confirmedPrograms == nil })
    }

    func testProgramDetailsRespectModeAndOnlyCountSuccessfulSpawns() throws {
        try projectFixture()
        let once = ProgramLaunch(database: runner.database, choose: { _ in .once })
        _ = try once.perform(request) { _, _ in 1 }
        XCTAssertTrue(try file.load().grants.allSatisfy { $0.trustedProjects.isEmpty })
        let session = ProgramLaunch(database: runner.database, choose: { _ in .session })
        XCTAssertThrowsError(try session.perform(request) { _, _ in 0 })
        let grant = try file.load().grants[0]
        let project = try XCTUnwrap(grant.trustedProjects.first)
        XCTAssertEqual(project.mode, "仅限原会话")
        XCTAssertNil(project.lastUsed)
        _ = try runner.perform(request) { _, _ in 2 }
        let saved = try file.save(registry)
        XCTAssertEqual(saved.grants[0].trustedProjects.first?.firstConfirmed, project.firstConfirmed)
        XCTAssertNotNil(saved.grants[0].trustedProjects.first?.lastUsed)
        XCTAssertEqual(approvals, 0)
    }

    @MainActor
    func testProgramTrustRowsLayoutOffscreen() async throws {
        _ = NSApplication.shared
        var grant = registry.grants[0]
        let digest = Data(repeating: 2, count: 32)
        grant.confirmedPrograms = [Data(repeating: 1, count: 32), digest]
        grant.programDetails = [ProgramTrust(digest: digest, directory: "/demo/项目 A",
            directoryScope: true, sessionOnly: false, firstConfirmed: .now, lastUsed: .now)]
        let view = NSHostingView(rootView: ProgramTrustList(grant: grant) { _ in XCTFail() }.frame(width: 620))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(grant.unlabelledConfirmationCount, 1)
        XCTAssertEqual(grant.trustedProjects.first?.name, "项目 A")
        XCTAssertGreaterThan(view.fittingSize.height, 65)
    }
}

extension ProgramLaunchTests {
    private var java: String { root.path + "/jdk/bin/java" }

    private func springFixture() throws {
        try FileManager.default.createDirectory(atPath: root.path + "/jdk/bin", withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: java)
        try "fixture".write(to: root.appending(path: "jdk/release"), atomically: true, encoding: .utf8)
        try buildJar("first.jar")
        request = ProgramRequest(directory: root.path, sources: [
            ProgramSource(kind: .postgresql, connection: "demo",
                          springBoot: SpringBinding(binding: .dynamic, name: "master", primary: true)),
            ProgramSource(kind: .postgresql, connection: "demo",
                          springBoot: SpringBinding(binding: .dynamic, name: "second2"))
        ])
    }

    private func buildJar(_ name: String, yaml: String = "spring:\n  application:\n    name: sample") throws {
        try yaml.write(to: root.appending(path: "application.yaml"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: root.appending(path: "application.yaml")) }
        let process = Process()
        process.currentDirectoryURL = root
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        let lib = root.appending(path: "BOOT-INF/lib")
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        try Data().write(to: lib.appending(path: "jackson-databind-fixture.jar"))
        process.arguments = ["-q", name, "application.yaml", "BOOT-INF/lib/jackson-databind-fixture.jar"]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    func testSpringPreflightAndProjectTrustAcrossRebuilds() throws {
        try springFixture()
        let input = try ProgramRequest.decode(JSONEncoder().encode(request!), launch: false)
        XCTAssertEqual(try runner.perform(input)["count"] as? Int, 2)
        XCTAssertEqual(reads + approvals, 0)
        func start(_ entry: String, _ profile: String = "test") throws {
            request.command = [java, "-Dflowable.eventregistry.enabled=false", "-Dflowable.database-schema-update=false",
                               "-jar", entry, "--spring.profiles.active=\(profile)", "--server.address=127.0.0.1", "--server.port=0"]
            request.sessionID = UUID()
            _ = try runner.perform(request) { review, env in
                XCTAssertTrue(review.project?.contains("整个项目目录") == true)
                XCTAssertTrue(review.mappings[0].contains("Spring Boot"))
                XCTAssertEqual(Set(env.keys), ["SPRING_APPLICATION_JSON"])
                let data = Data(try XCTUnwrap(env["SPRING_APPLICATION_JSON"]).utf8)
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
                let dynamic = try XCTUnwrap(object.value(forKeyPath: "spring.datasource.dynamic") as? NSDictionary)
                XCTAssertEqual(dynamic["primary"] as? String, "master")
                for key in ["master", "second2"] {
                    let db = try XCTUnwrap(dynamic.value(forKeyPath: "datasource." + key) as? [String: String])
                    XCTAssertEqual(db["url"], "jdbc:postgresql://localhost:5432/sample")
                    XCTAssertEqual(db["username"], "reader")
                    XCTAssertEqual(db["driver-class-name"], "org.postgresql.Driver")
                    XCTAssertEqual(db["password"], self.registry.connections[0].credentialID?.uuidString)
                }
                return 42
            }
        }
        try start("first.jar")
        try buildJar("first.jar", yaml: "service: rebuilt")
        try start(root.path + "/first.jar")
        XCTAssertEqual(approvals, 1)
        try buildJar("other.jar")
        try start("other.jar")
        try start("other.jar", "local")
        XCTAssertEqual(approvals, 1)
        registry = try file.load()
        XCTAssertEqual(registry.grants[0].trustedProjects.count, 1)
        let project = try XCTUnwrap(registry.grants[0].trustedProjects.first)
        XCTAssertNil(project.javaEntry)
        XCTAssertNil(project.confirmations.first?.javaRuntime)
        registry = try file.forgetProject(project, grantID: registry.grants[0].id)
        try start("first.jar")
        XCTAssertEqual(approvals, 2)
        try start("other.jar")
        XCTAssertEqual(approvals, 2)
        registry.grants[0].pausedAt = .now
        registry = try file.save(registry)
        denied("paused")
        XCTAssertEqual(reads, 12)
    }

    func testSpringRefusesOverridesAndOutsideJarsBeforePrompt() throws {
        try springFixture()
        try FileManager.default.createSymbolicLink(atPath: root.path + "/link.jar", withDestinationPath: "/usr/bin/true")
        for args in [["-jar", "../other.jar"], ["-jar", "link.jar"], ["-jar", "@args.jar"],
                     ["-jar", "absent.jar"], ["-jar", "first.jar", "--spring.config.location=other"],
                     ["-jar", "first.jar", "--spring.datasource.username=other"],
                     ["-jar", "first.jar", "--server.port=99999"], ["-javaagent:agent.jar", "-jar", "first.jar"],
                     ["@options", "-jar", "first.jar"], ["-cp", "first.jar", "Other"]] {
            request.command = [java] + args
            denied("invalid_project_scope")
        }
        request.command = nil
        let original = request.sources[1]
        for binding in [SpringBinding(binding: .dynamic, name: "master"),
                        SpringBinding(binding: .dynamic, name: "extra", primary: true),
                        SpringBinding(binding: .dynamic, name: "Bad.Name"),
                        SpringBinding(binding: .standard)] {
            request.sources[1].springBoot = binding
            denied("invalid_spring_binding")
        }
        request.sources = [original]
        denied("invalid_spring_binding")
        request.sources[0].springBoot?.primary = true
        request.sources[0].envPrefix = "KOMO_LEFT"
        denied("invalid_request")
        XCTAssertEqual(approvals + reads, 0)
    }

    func testChangedJarDuringConfirmationDoesNotReleaseSecrets() throws {
        try springFixture()
        request.command = [java, "-jar", "first.jar"]
        denied("target_changed", using: ProgramLaunch(database: runner.database, confirm: { _ in
            try? self.buildJar("first.jar", yaml: "changed: true")
            return true
        }))
        XCTAssertEqual(approvals + reads, 0)
    }

    func testSpringStandardJSONAndCredentialBoundary() throws {
        try springFixture()
        let binding = SpringBinding(binding: .standard)
        let target = ConnectionTarget(kind: .postgresql, address: "[::1]:5450", resource: "db ?#", account: "reader")
        XCTAssertEqual(try binding.properties(for: target)["url"], "jdbc:postgresql://[::1]:5450/db%20%3F%23")
        request.sources = [ProgramSource(kind: .postgresql, connection: "demo", springBoot: binding)]
        request.command = [java, "-jar", "first.jar"]
        let sample = "引号\"美元$反斜线\\换行\n"
        let launch = ProgramLaunch(database: DatabaseRead(file: file, credentialExists: { _ in true },
                                                          readCredential: { _ in sample }), confirm: { _ in true })
        _ = try launch.perform(request) { review, env in
            let data = Data(try XCTUnwrap(env["SPRING_APPLICATION_JSON"]).utf8)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
            XCTAssertEqual(object.value(forKeyPath: "spring.datasource.password") as? String, sample)
            XCTAssertFalse(review.mappings.joined().contains(sample))
            return 1
        }
        XCTAssertFalse(SpringBinding.safeLiteral("${placeholder}"))
    }
}

extension ProgramLaunchTests {
    func testSpringArchiveStructureWhenRequested() throws {
        let env = ProcessInfo.processInfo.environment
        guard let directory = env["KOMO_SPRING_PROJECT"], let jar = env["KOMO_SPRING_JAR"],
              let java = env["KOMO_SPRING_JAVA"] else { throw XCTSkip("No optional Spring archive selected") }
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let args = [java, "-jar", jar, "--spring.profiles.active=local"]
        _ = try XCTUnwrap(ProjectScope.identity(command: args, root: root))
    }

    func testPreflightIssueFieldsStayRedacted() throws {
        request.command = nil
        request.sources[0].urlKey = "missing"
        request.sources[1].config = "../other.json"
        XCTAssertThrowsError(try runner.perform(request)) { error in
            let response = (error as? DatabaseReadError)?.response
            let checks = response?["sources"] as? [[String: Any]]
            XCTAssertEqual(checks?[0]["reason"] as? String, "field_missing")
            XCTAssertEqual(checks?[1]["reason"] as? String, "invalid_config_path")
            XCTAssertEqual(checks?[1]["field"] as? String, "sources[1].config")
            XCTAssertFalse(String(describing: response).contains("other.json"))
        }
    }

    func testConfirmationFailureReasonAndNoRetry() throws {
        let runs = ProgramRuns(directory: root.appending(path: "confirmation"))
        for mode in [ProgramLaunch.Mode.busy, .timeout, nil] {
            let reason = mode == .busy ? "busy" : (mode == .timeout ? "timeout" : "cancelled")
            request.idempotencyKey = reason
            let launch = ProgramLaunch(database: runner.database, choose: { _ in mode })
            let result = try runs.run(request, launch: launch)
            XCTAssertEqual(result["decision"] as? String, "launch_not_confirmed")
            XCTAssertEqual(result["reason"] as? String, reason)
            XCTAssertEqual(try runs.run(request, launch: runner)["replayed"] as? Bool, true)
        }
        XCTAssertEqual(approvals + reads, 0)
    }
}

extension ProgramLaunchTests {
    func testSpringDynamicMasterRequestAndPreflightErrors() throws {
        let source = #"{"kind":"postgresql","connection":"demo","springBoot":{"binding":"dynamic","name":"master","primary":true}}"#
        func decode(_ json: String) throws -> ProgramRequest {
            try ProgramRequest.decode(Data("{\"directory\":\"\(root.path)\",\"sources\":[\(json)]}".utf8), launch: false)
        }
        let check = try decode(source)
        XCTAssertEqual(try runner.perform(check)["count"] as? Int, 1)
        XCTAssertThrowsError(try decode(source.replacingOccurrences(of: "\"primary\"", with: "\"url\"")))
        request = check
        request.sources[0].springBoot?.jdbcOptionsProfile = "unknown"
        denied("invalid_spring_binding")
        request = check
        request.sources[0].connection = "absent"
        request.sources.append(ProgramSource(kind: .postgresql, connection: "demo", purpose: "missing",
                                            springBoot: SpringBinding(binding: .dynamic, name: "second")))
        XCTAssertThrowsError(try runner.perform(request)) { error in
            XCTAssertEqual((error as? DatabaseReadError)?.checks, [.missing, .grant])
        }
        XCTAssertEqual(approvals + reads, 0)
    }

    func testProjectExecutablesAndJarShareDirectoryButNeverTrustAnotherRoot() throws {
        try springFixture()
        request.command = [java, "-jar", "first.jar"]
        request.sources = [ProgramSource(kind: .postgresql, connection: "demo", envPrefix: "KOMO_SOURCE")]
        _ = try runner.perform(request) { _, _ in 1 }
        let tool = root.appending(path: "worker")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: tool.path)
        request.command = [tool.path]
        _ = try runner.perform(request) { _, _ in 2 }
        XCTAssertEqual(approvals, 1)
        request.command = [tool.path, "--input=../outside"]
        denied("invalid_project_scope")
        XCTAssertEqual(reads, 2)
    }

    func testOnlyConnectionsIdentifyProjectAcrossMappingsAndRedis() throws {
        try springFixture()
        request.command = [java, "-jar", "first.jar", "--jobs.enabled=false"]
        request.sources = [request.sources[0]]
        try buildJar("first.jar", yaml: "spring.config.import: project.yml")
        _ = try runner.perform(request) { _, _ in 1 }
        request.sources = [ProgramSource(kind: .redis, config: "missing.yml"),
                           ProgramSource(kind: .postgresql, connection: "demo", envPrefix: "KOMO_PROJECT")]
        request.sessionID = UUID()
        _ = try runner.perform(request) { _, env in
            XCTAssertEqual(Set(env.keys), Set(["HOST","PORT","DATABASE","USER","PASSWORD"].map { "KOMO_PROJECT_" + $0 }))
            return 2
        }
        XCTAssertEqual(approvals, 1)
        request.sources.append(ProgramSource(kind: .mysql, connection: "cache", envPrefix: "KOMO_SECOND"))
        _ = try runner.perform(request) { _, _ in 3 }
        XCTAssertEqual(approvals, 2)
        request.sources.reverse()
        _ = try runner.perform(request) { _, _ in 4 }
        XCTAssertEqual(approvals, 2)
    }

    func testDirectoryConsentSurvivesConfigProfileAndEntryChanges() throws {
        try springFixture()
        request.sources = [request.sources[0]]
        let config = root.appending(path: "local.yml")
        let options = root.appending(path: "switches.properties")
        let content = "integration:\n  write-enabled: false\njobs:\n  enabled: false\n"
        try content.write(to: config, atomically: true, encoding: .utf8)
        try "jobs.enabled=false".write(to: options, atomically: true, encoding: .utf8)
        func start(_ jar: String, _ location: String) throws {
            request.command = [java, "-jar", jar, "--spring.profiles.active=local",
                               "--server.address=127.0.0.1", "--server.port=0", SpringLocation.flag + location]
            request.sessionID = UUID()
            _ = try runner.perform(request) { review, env in
                let first = try XCTUnwrap(review.command.last?.split(separator: ",").first)
                XCTAssertEqual(String(first), SpringLocation.flag + "file:" + config.resolvingSymlinksInPath().path)
                XCTAssertEqual(Set(env.keys), ["SPRING_APPLICATION_JSON"])
                XCTAssertFalse(review.mappings.joined().contains("write-enabled"))
                return 1
            }
        }
        try start("first.jar", "optional:file:./local.yml")
        try buildJar("second.jar")
        try start("second.jar", config.absoluteString + ",file:switches.properties")
        try (content + "feature: updated\n").write(to: config, atomically: true, encoding: .utf8)
        try start("second.jar", "local.yml")
        XCTAssertEqual(approvals, 1)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), content + "feature: updated\n")
        request.access = [.readWrite]
        try start("second.jar", "file:" + config.path)
        XCTAssertEqual(approvals, 2)
        try "spring.datasource.dynamic.datasource.other.url: ignored".write(
            to: root.appending(path: "local-local.yml"), atomically: true, encoding: .utf8)
        try start("second.jar", "local.yml")
        XCTAssertEqual(approvals, 2)
        XCTAssertEqual(reads, 5)
    }

    func testSpringLocationRejectsEscapesAndUnverifiedFiles() throws {
        try springFixture()
        let file = root.appending(path: "sample.yml")
        try "feature: disabled".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: root.path + "/link.yml", withDestinationPath: file.path)
        for location in ["file:../sample.yml", "file:/outside/file.yml", "https://invalid.invalid/file.yml",
                         "classpath:sample.yml", "file://host/sample.yml", "file:link.yml", "optional:file:missing.yml",
                         "file:sample.yml,file:./sample.yml", "file:*.yaml", "file:sample.yml;other", "file:.", "sample.yml,"] {
            request.command = [java, "-jar", "first.jar", SpringLocation.flag + location]
            denied("invalid_spring_location")
        }
        XCTAssertEqual(approvals + reads, 0)
    }

    func testConfigChangedDuringPromptAbortsBeforeSecrets() throws {
        try springFixture()
        let file = root.appending(path: "local.properties")
        try "jobs.enabled=false".write(to: file, atomically: true, encoding: .utf8)
        request.command = [java, "-jar", "first.jar", SpringLocation.flag + "local.properties"]
        denied("target_changed", using: ProgramLaunch(database: runner.database, confirm: { _ in
            try? "jobs.enabled=true".write(to: file, atomically: true, encoding: .utf8)
            return true
        }))
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(try self.file.load().grants.allSatisfy { $0.trustedProjects.isEmpty })
    }

    func testJavaFailureOutputOnlyReturnsCategory() throws {
        try springFixture()
        let fixture = "#!/bin/sh\necho 'synthetic-private-text APPLICATION FAILED TO START' >&2\necho 'PortInUseException: synthetic-account' >&2\nexit 1\n"
        try fixture.write(toFile: java, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: java)
        request.command = [java, "-jar", "first.jar"]
        request.idempotencyKey = "failure-fixture"
        let folder = root.appending(path: "journal")
        let runs = ProgramRuns(directory: folder)
        _ = try runs.run(request, launch: runner)
        let query = ProgramQuery.lookup("failure-fixture")
        for _ in 0..<200 {
            if try runs.query(query)["status"] as? String == "failed" { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        let client = PermitServiceClient(directory: root.appending(path: "socket").path)
        let service = try PermitService(directory: client.directory, programQuery: { try runs.query($0) })
        defer { withExtendedLifetime(service) {} }
        let status = try client.programQuery(query)
        XCTAssertEqual(status["status"] as? String, "failed")
        XCTAssertEqual(status["stage"] as? String, "startup")
        XCTAssertEqual(status["startupFailure"] as? String, "port")
        let history = try String(contentsOf: folder.appending(path: "runs.json"), encoding: .utf8)
        for secret in ["synthetic-private-text", "synthetic-account", "PortInUseException"] {
            XCTAssertFalse(history.contains(secret))
            XCTAssertFalse(String(describing: status).contains(secret))
        }
    }
}
