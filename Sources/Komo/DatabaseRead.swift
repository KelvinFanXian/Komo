import Darwin
import Foundation

struct DatabaseReadError: Error {
    let code: String

    init(_ code: String) { self.code = code }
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

    func run(connection alias: String, purpose: String, sql: String) throws -> [String: Any] {
        let request = PermitRequest(connection: alias, operation: .read, purpose: purpose)
        guard !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              sql.utf8.count <= 16_384, !sql.utf8.contains(0) else {
            throw DatabaseReadError("invalid_query")
        }

        let registered = try authorizedConnection(request)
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
        } catch {
            throw DatabaseReadError("credential_unavailable")
        }

        // Revalidate immediately before opening a socket and again before running caller SQL.
        let driver = try PostgresDriver()
        try revalidate(registered, request: request)
        let session = try driver.connect([
            ("host", connectHost), ("port", String(locator.port ?? 5432)),
            ("dbname", target.resource), ("user", target.account), ("password", password),
            ("connect_timeout", "5"), ("client_encoding", "UTF8"), ("gssencmode", "disable"),
            ("sslmode", "prefer"), ("application_name", "Komo MCP"),
            ("options", "-c default_transaction_read_only=on -c statement_timeout=5000 -c lock_timeout=2000")
        ])
        defer { driver.finish(session) }
        try driver.command("BEGIN TRANSACTION READ ONLY", on: session)
        let verified = try driver.tuples("""
            SELECT pg_catalog.current_database(), session_user, current_user,
                   pg_catalog.current_setting('transaction_read_only'),
                   pg_catalog.current_setting('default_transaction_read_only')
            """, on: session) { result in
            driver.row(result, at: 0)
        }
        guard verified == [target.resource, target.account, target.account, "on", "on"] else {
            throw DatabaseReadError("session_mismatch")
        }
        try revalidate(registered, request: request)
        // DECLARE accepts a SELECT query. The extended protocol rejects additional statements.
        try driver.command("DECLARE komo_read NO SCROLL CURSOR FOR \(sql)", on: session)
        try revalidate(registered, request: request)
        let rows = try driver.tuples("FETCH FORWARD \(Self.rowLimit + 1) FROM komo_read", on: session) { result in
            formatRows(result, driver: driver, protected: [target.address, connectHost, target.account, target.resource, password])
        }
        try driver.command("ROLLBACK", on: session)
        return rows
    }

    private func authorizedConnection(_ request: PermitRequest) throws -> PermitConnection {
        guard let registry = try? file.load() else { throw DatabaseReadError("local_state_unavailable") }
        let decision = registry.decision(for: request, at: Date(), credentialExists: credentialExists)
        guard decision == .allowed else { throw DatabaseReadError(decision.rawValue) }
        guard let registered = registry.connections.first(where: { $0.alias == request.connection }) else {
            throw DatabaseReadError("unknown_connection")
        }
        return registered
    }

    private func revalidate(_ original: PermitConnection, request: PermitRequest) throws {
        let latest = try authorizedConnection(request)
        guard latest.id == original.id, latest.targetRevision == original.targetRevision,
              latest.target == original.target, latest.credentialID == original.credentialID else {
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
