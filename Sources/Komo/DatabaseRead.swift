import Darwin
import Foundation

enum ProgramIssue: String, Codable {
    case configPath = "invalid_config_path", configSyntax = "unsupported_config_format"
    case missingField = "field_missing", dynamicField = "dynamic_value", jdbc = "unsupported_jdbc_url"
    case cancelled, busy, timeout

    var field: String {
        switch self {
        case .configPath, .configSyntax: "config"
        case .jdbc: "urlKey"
        case .missingField, .dynamicField: "target"
        default: "confirmation"
        }
    }
}

struct DatabaseReadError: Error {
    let code: String

    let checks: [ProgramSourceCheck]

    let issues: [ProgramIssue?]

    init(_ code: String, checks: [ProgramSourceCheck] = [], issues: [ProgramIssue?] = []) {
        self.issues = issues
        self.code = code
        self.checks = checks
    }

    var response: [String: Any] {
        var result: [String: Any] = ["decision": code]
        if !checks.isEmpty {
            result["stage"] = "preflight"
            result.merge(ProgramSourceCheck.preflightGuidance(checks)) { current, _ in current }
            result["sources"] = checks.enumerated().map { index, check -> [String: Any] in
                var source: [String: Any] = ["sourceIndex": index, "status": check.rawValue, "nextAction": check.nextAction]
                if check.blocksLaunch {
                    let issue = issues.indices.contains(index) ? issues[index] : nil
                    source["reason"] = issue?.rawValue ?? check.rawValue
                    source["field"] = "sources[\(index)]." + (issue?.field ?? (check == .grant ? "purpose" : "connection"))
                }
                return source
            }
        }
        if code == "invalid_spring_binding" {
            result["stage"] = "binding"
            result["field"] = "sources[].springBoot"
            result["nextAction"] = "使用 PostgreSQL 登记连接。标准源限一个，动态源用唯一小写字母数字名称且仅一个主源，不混用配置模式或自定义参数方案。"
        }
        return result
    }
}

struct DatabaseRead {
    static let rowLimit: Int32 = 100

    let file: PermitFile
    let credentialExists: (UUID) -> Bool
    let readCredential: (UUID) throws -> String

    init(file: PermitFile = .local, credentialExists: @escaping (UUID) -> Bool = PermitKeychain.exists,
         readCredential: @escaping (UUID) throws -> String = PermitKeychain.read) {
        self.file = file
        self.credentialExists = credentialExists
        self.readCredential = readCredential
    }

    func run(_ input: ReadRequest) throws -> [String: Any] {
        try run(input, cancelled: { false })
    }

    func run(_ input: ReadRequest, cancelled: () -> Bool, server: SQLServerRead = .init()) throws -> [String: Any] {
        let sql = input.sql
        let request = PermitRequest(connection: input.connection, operation: .read, purpose: input.purpose)
        guard !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              sql.utf8.count <= 16_384, !sql.utf8.contains(0) else {
            throw DatabaseReadError("invalid_query")
        }

        let registered = try authorizedConnection(request)
        let target = registered.target
        if target.kind == .sqlServer {
            return try server.run(input, target: target, certificate: registered.serverCertificate, password: {
                guard let id = registered.credentialID, let secret = try? readCredential(id),
                      !secret.isEmpty, !secret.utf8.contains(0) else { throw DatabaseReadError("credential_unavailable") }
                return secret
            }, validate: {
                if cancelled() { throw DatabaseReadError("query_cancelled") }
                try revalidate(registered, request: request)
            }, cancelled: cancelled)
        }
        guard input.parameters.isEmpty else { throw DatabaseReadError("invalid_parameters") }
        let (driver, session, protected) = try connect(registered, request: request)
        defer { driver.finish(session) }
        try driver.begin(on: session, target: target, readOnly: true)
        try revalidate(registered, request: request)
        // DECLARE accepts a SELECT query. The extended protocol rejects additional statements.
        try driver.command("DECLARE komo_read NO SCROLL CURSOR FOR \(sql)", on: session)
        try revalidate(registered, request: request)
        let rows = try driver.tuples("FETCH FORWARD \(Self.rowLimit + 1) FROM komo_read", on: session) { result in
            formatRows(result, driver: driver, protected: protected)
        }
        try driver.command("ROLLBACK", on: session)
        return rows
    }

    private func connect(_ registered: PermitConnection, request: PermitRequest) throws
        -> (PostgresDriver, OpaquePointer, [String]) {
        let target = registered.target
        guard target.kind == .postgresql else { throw DatabaseReadError("unsupported_database") }
        guard let locator = URLComponents(string: "postgresql://\(target.address)"),
              let host = locator.host, !host.isEmpty, !host.contains(","), !host.contains("/"),
              ![host, target.resource, target.account].contains(where: { $0.utf8.contains(0) }),
              let credentialID = registered.credentialID else { throw DatabaseReadError("incomplete_target") }
        let connectHost = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        let password: String
        do {
            password = try readCredential(credentialID)
            guard !password.isEmpty, !password.utf8.contains(0) else { throw DatabaseReadError("credential_unavailable") }
        } catch {
            throw DatabaseReadError("credential_unavailable")
        }

        let driver = try PostgresDriver()
        let readOnlyOption = request.operation == .read ? "-c default_transaction_read_only=on " : ""
        try revalidate(registered, request: request)
        let session = try driver.connect([
            ("host", connectHost), ("port", String(locator.port ?? 5432)),
            ("dbname", target.resource), ("user", target.account), ("password", password),
            ("connect_timeout", "5"), ("client_encoding", "UTF8"), ("gssencmode", "disable"),
            ("sslmode", "prefer"), ("application_name", "Komo MCP"),
            ("options", "\(readOnlyOption)-c standard_conforming_strings=on -c statement_timeout=5000 -c lock_timeout=2000")
        ])
        return (driver, session, [target.address, connectHost, target.account, target.resource, password])
    }

    func mutate(_ input: MutationRequest) throws -> [String: Any] {
        try mutate(input) { registered, request in
            let (driver, session, _) = try connect(registered, request: request)
            return MutationSession(begin: {
                try driver.begin(on: session, target: registered.target, readOnly: false)
            }, execute: { sql in
                try driver.executeChange(sql, on: session)
            }, commit: {
                let (tag, _) = try driver.executeChange("COMMIT", on: session)
                guard tag == "COMMIT" else { throw DatabaseReadError("commit_failed") }
            }, rollback: {
                try? driver.command("ROLLBACK", on: session)
            }, close: { driver.finish(session) })
        }
    }

    func mutate(_ input: MutationRequest,
                open: (PermitConnection, PermitRequest) throws -> MutationSession) throws -> [String: Any] {
        let change = try PostgresMutation(sql: input.sql, operation: input.operation)
        if let expected = input.expectedRows, expected < 0 || change.operation != .write {
            throw DatabaseReadError("invalid_request")
        }
        let request = PermitRequest(connection: input.connection, operation: change.operation, purpose: input.purpose)
        let registered = try authorizedConnection(request)
        guard registered.target.kind == .postgresql else { throw DatabaseReadError("unsupported_database") }
        let transaction = try open(registered, request)
        var committed = false
        defer {
            if !committed { transaction.rollback() }
            transaction.close()
        }
        try transaction.begin()
        try revalidate(registered, request: request)
        let (tag, rows) = try transaction.execute(input.sql)
        var reply: [String: Any] = ["decision": "allowed", "command": change.command, "committed": true]
        switch change.operation {
        case .write:
            guard let rows, rows >= 0, tag == (change.command == "INSERT" ? "INSERT 0 \(rows)" : "\(change.command) \(rows)") else {
                throw DatabaseReadError("command_mismatch")
            }
            if let expected = input.expectedRows, rows != expected { throw DatabaseReadError("row_count_mismatch") }
            reply["affectedRows"] = rows
        case .ddl:
            guard tag == change.command else { throw DatabaseReadError("command_mismatch") }
        default: throw DatabaseReadError("wrong_operation")
        }
        try revalidate(registered, request: request)
        do { try transaction.commit() } catch { throw DatabaseReadError("commit_unknown") }
        committed = true
        return reply
    }

    func authorizedConnection(_ request: PermitRequest) throws -> PermitConnection {
        guard let registry = try? file.load() else { throw DatabaseReadError("local_state_unavailable") }
        let decision = registry.decision(for: request, at: Date(), credentialExists: credentialExists)
        guard decision == .allowed else { throw DatabaseReadError(decision.rawValue) }
        guard let registered = registry.connections.first(where: { $0.alias == request.connection }) else {
            throw DatabaseReadError("unknown_connection")
        }
        return registered
    }

    func revalidate(_ original: PermitConnection, request: PermitRequest) throws {
        let latest = try authorizedConnection(request)
        guard latest.id == original.id, latest.targetRevision == original.targetRevision,
              latest.target == original.target, latest.serverCertificate == original.serverCertificate,
              latest.credentialID == original.credentialID else {
            throw DatabaseReadError("target_changed")
        }
    }

    private func formatRows(_ result: OpaquePointer, driver: PostgresDriver, protected: [String]) -> [String: Any] {
        let protected = protected.filter { !$0.isEmpty }
        func containsPrivateValue(_ text: String) -> Bool {
            protected.contains { text.range(of: $0, options: .caseInsensitive) != nil }
        }

        var budget = 32_768
        var truncated = driver.tupleCount(result) > Self.rowLimit
        let columns = (0..<driver.fieldCount(result)).map { index -> (String, Bool) in
            let name = driver.fieldName(result, index).map(String.init(cString:)) ?? ""
            let credentialField = name.range(
                of: "password|passwd|pwd|token|secret|salt|digest|hash|credential|api.?key|private.?key|cookie|口令|密码|凭据|令牌|密钥",
                options: [.regularExpression, .caseInsensitive]
            ) != nil
            let privateName = containsPrivateValue(name)
            return (privateName ? "[redacted]" : name, credentialField || privateName)
        }

        var rows = [[Any]]()
        rowLoop: for row in 0..<min(driver.tupleCount(result), Self.rowLimit) {
            var values = [Any]()
            for (index, column) in columns.enumerated() {
                let field = Int32(index)
                if driver.isNull(result, row, field) != 0 {
                    values.append(NSNull())
                } else if column.1 {
                    values.append("[redacted]")
                } else if driver.fieldLength(result, row, field) > 4_096 {
                    values.append("[truncated]")
                    truncated = true
                } else {
                    let value = driver.fieldValue(result, row, field).map(String.init(cString:)) ?? ""
                    values.append(containsPrivateValue(value) ? "[redacted]" : value)
                }
            }
            guard let encoded = try? JSONSerialization.data(withJSONObject: values), encoded.count <= budget else {
                truncated = true
                break rowLoop
            }
            budget -= encoded.count
            rows.append(values)
        }
        return ["decision": "allowed", "columns": columns.map(\.0), "rows": rows, "truncated": truncated]
    }
}

struct MutationRequest: Codable, Sendable {
    let connection: String
    let purpose: String
    let operation: PermitOperation
    let sql: String
    var expectedRows: Int?
}

struct MutationSession {
    let begin: () throws -> Void
    let execute: (String) throws -> (String, Int?)
    let commit: () throws -> Void
    let rollback: () -> Void
    let close: () -> Void
}

private final class PostgresDriver {
    private typealias Connect = @convention(c) (
        UnsafePointer<UnsafePointer<CChar>?>?, UnsafePointer<UnsafePointer<CChar>?>?, Int32
    ) -> OpaquePointer?
    private typealias Execute = @convention(c) (
        OpaquePointer, UnsafePointer<CChar>, Int32, UnsafePointer<UInt32>?,
        UnsafePointer<UnsafePointer<CChar>?>?, UnsafePointer<Int32>?, UnsafePointer<Int32>?, Int32
    ) -> OpaquePointer?
    private typealias Status = @convention(c) (OpaquePointer) -> Int32
    private typealias Release = @convention(c) (OpaquePointer) -> Void
    private typealias Notice = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void
    private typealias SetNotice = @convention(c) (OpaquePointer, Notice, UnsafeMutableRawPointer?) -> Notice?
    private typealias FieldString = @convention(c) (OpaquePointer, Int32) -> UnsafePointer<CChar>?
    private typealias Value = @convention(c) (OpaquePointer, Int32, Int32) -> UnsafePointer<CChar>?
    private typealias FieldInt = @convention(c) (OpaquePointer, Int32, Int32) -> Int32

    private let handle: UnsafeMutableRawPointer
    private let openConnection: Connect
    private let status: Status
    private let execute: Execute
    private let clear: Release
    private typealias ResultText = @convention(c) (OpaquePointer) -> UnsafePointer<CChar>?
    private let commandStatus: ResultText
    private let commandTuples: ResultText
    private let resultStatus: Status
    private let setNotice: SetNotice
    let finish: @convention(c) (OpaquePointer) -> Void
    let tupleCount: @convention(c) (OpaquePointer) -> Int32
    let fieldCount: @convention(c) (OpaquePointer) -> Int32
    let fieldName: @convention(c) (OpaquePointer, Int32) -> UnsafePointer<CChar>?
    let fieldValue: @convention(c) (OpaquePointer, Int32, Int32) -> UnsafePointer<CChar>?
    let isNull: @convention(c) (OpaquePointer, Int32, Int32) -> Int32
    let fieldLength: @convention(c) (OpaquePointer, Int32, Int32) -> Int32

    init() throws {
        let locations = [
            "/opt/homebrew/opt/libpq/lib/libpq.5.dylib",
            "/usr/local/opt/libpq/lib/libpq.5.dylib"
        ]
        guard let handle = locations.lazy.compactMap({ dlopen($0, RTLD_NOW | RTLD_LOCAL) }).first else {
            throw DatabaseReadError("postgres_driver_unavailable")
        }
        func symbol<T>(_ name: String, _ type: T.Type) throws -> T {
            guard let address = dlsym(handle, name) else { throw DatabaseReadError("postgres_driver_unavailable") }
            return unsafeBitCast(address, to: type)
        }
        do {
            self.handle = handle
            openConnection = try symbol("PQconnectdbParams", Connect.self)
            status = try symbol("PQstatus", Status.self)
            execute = try symbol("PQexecParams", Execute.self)
            clear = try symbol("PQclear", Release.self)
            commandStatus = try symbol("PQcmdStatus", ResultText.self)
            commandTuples = try symbol("PQcmdTuples", ResultText.self)
            resultStatus = try symbol("PQresultStatus", Status.self)
            setNotice = try symbol("PQsetNoticeProcessor", SetNotice.self)
            finish = try symbol("PQfinish", Release.self)
            tupleCount = try symbol("PQntuples", Status.self)
            fieldCount = try symbol("PQnfields", Status.self)
            fieldName = try symbol("PQfname", FieldString.self)
            fieldValue = try symbol("PQgetvalue", Value.self)
            isNull = try symbol("PQgetisnull", FieldInt.self)
            fieldLength = try symbol("PQgetlength", FieldInt.self)
        } catch {
            dlclose(handle)
            throw error
        }
    }

    deinit { dlclose(handle) }

    func connect(_ parameters: [(String, String)]) throws -> OpaquePointer {
        let keys = parameters.map { strdup($0.0) }
        let values = parameters.map { strdup($0.1) }
        defer {
            keys.forEach { free($0) }
            values.forEach { free($0) }
        }
        guard !keys.contains(nil), !values.contains(nil),
              let session = openConnection(keys.map { $0.map { UnsafePointer<CChar>($0) } } + [nil],
                                           values.map { $0.map { UnsafePointer<CChar>($0) } } + [nil], 0) else {
            throw DatabaseReadError("database_connection_failed")
        }
        guard status(session) == 0 else {
            finish(session)
            throw DatabaseReadError("database_connection_failed")
        }
        _ = setNotice(session, { _, _ in }, nil)
        return session
    }

    func begin(on session: OpaquePointer, target: ConnectionTarget, readOnly: Bool) throws {
        try command(readOnly ? "BEGIN TRANSACTION READ ONLY" : "BEGIN", on: session)
        let verified = try tuples("""
            SELECT pg_catalog.current_database(), session_user, current_user,
                   pg_catalog.current_setting('transaction_read_only'),
                   pg_catalog.current_setting('default_transaction_read_only'),
                   pg_catalog.current_setting('standard_conforming_strings'),
                   pg_catalog.current_setting('client_encoding')
            """, on: session) { row($0, at: 0) }
        let mode = readOnly ? "on" : "off"
        guard verified == [target.resource, target.account, target.account, mode, mode, "on", "UTF8"] else {
            throw DatabaseReadError("session_mismatch")
        }
    }

    func executeChange(_ sql: String, on session: OpaquePointer) throws -> (String, Int?) {
        try withResult(sql, on: session, expectedStatus: 1) { result in
            let tag = commandStatus(result).map(String.init(cString:)) ?? ""
            let count = commandTuples(result).flatMap { Int(String(cString: $0)) }
            return (tag, count)
        }
    }

    func command(_ sql: String, on session: OpaquePointer) throws {
        try withResult(sql, on: session, expectedStatus: 1) { _ in }
    }

    func tuples<T>(_ sql: String, on session: OpaquePointer, _ body: (OpaquePointer) -> T) throws -> T {
        try withResult(sql, on: session, expectedStatus: 2, body)
    }

    func row(_ result: OpaquePointer, at row: Int32) -> [String] {
        guard row < tupleCount(result) else { return [] }
        return (0..<fieldCount(result)).map { field in
            fieldValue(result, row, field).map(String.init(cString:)) ?? ""
        }
    }

    private func withResult<T>(_ sql: String, on session: OpaquePointer, expectedStatus: Int32,
                               _ body: (OpaquePointer) -> T) throws -> T {
        guard let result = sql.withCString({ execute(session, $0, 0, nil, nil, nil, nil, 0) }) else {
            throw DatabaseReadError("database_query_failed")
        }
        defer { clear(result) }
        guard resultStatus(result) == expectedStatus else { throw DatabaseReadError("database_query_failed") }
        return body(result)
    }
}
