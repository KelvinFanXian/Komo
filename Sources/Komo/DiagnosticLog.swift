import Darwin
import Foundation

enum DiagnosticAction: String, Codable, Sendable {
    case permitCheck, databaseRead, databaseWrite, databaseDDL, databaseProbe
    case programCheck, programRun, programStatus, programHistory, programCancel, invalidRequest

    var label: String {
        switch self {
        case .permitCheck: "许可检查"
        case .databaseRead: "数据库读取"
        case .databaseWrite: "数据库写入"
        case .databaseDDL: "数据库结构变更"
        case .databaseProbe: "数据库试连"
        case .programCheck: "程序授权预检"
        case .programRun: "程序授权启动"
        case .programStatus: "程序状态"
        case .programHistory: "程序历史"
        case .programCancel: "停止程序"
        case .invalidRequest: "无效请求"
        }
    }
}

enum DiagnosticHint: String, Codable, Sendable {
    case sequence, upsertGuard, caseExpression, updateFrom, insertSelect, withClause, other

    var label: String {
        switch self {
        case .sequence: "序列语句"
        case .upsertGuard: "带条件的 Upsert"
        case .caseExpression: "CASE 表达式"
        case .updateFrom: "UPDATE FROM"
        case .insertSelect: "INSERT SELECT"
        case .withClause: "WITH 子句"
        case .other: "其他语法"
        }
    }

    // Discard identifiers, literals and values. Only fixed syntax categories leave the service.
    static func classify(_ sql: String) -> Self {
        var words: [String] = []
        var word = ""
        var quote: Character?
        var iterator = sql.makeIterator()
        while let character = iterator.next() {
            if let active = quote {
                if character == active { quote = nil }
                continue
            }
            if character == "'" || character == "\"" {
                if !word.isEmpty { words.append(word.uppercased()); word = "" }
                quote = character
            } else if character.isLetter || character == "_" {
                word.append(character)
            } else if !word.isEmpty {
                words.append(word.uppercased())
                word = ""
            }
        }
        if !word.isEmpty { words.append(word.uppercased()) }
        let terms = Set(words)
        if terms.contains("SEQUENCE") || terms.contains("SETVAL") { return .sequence }
        if terms.contains("CASE") { return .caseExpression }
        if words.first == "INSERT", terms.contains("CONFLICT"), terms.contains("WHERE") { return .upsertGuard }
        if words.first == "UPDATE", terms.contains("FROM") { return .updateFrom }
        if words.first == "INSERT", terms.contains("SELECT") { return .insertSelect }
        if words.first == "WITH" { return .withClause }
        return .other
    }
}

struct DiagnosticEntry: Codable, Identifiable, Sendable {
    let id: UUID
    let time: Date
    let action: DiagnosticAction
    let decision: String
    let durationMilliseconds: Int
    let hint: DiagnosticHint?
    let returnedRows: Int?
    let responseBytes: Int?
    let truncated: Bool?

    init(time: Date = .now, action: DiagnosticAction, decision: String,
         durationMilliseconds: Int, hint: DiagnosticHint? = nil, requestID: UUID? = nil,
         returnedRows: Int? = nil, responseBytes: Int? = nil, truncated: Bool? = nil) {
        id = requestID ?? UUID()
        self.returnedRows = returnedRows
        self.responseBytes = responseBytes
        self.truncated = truncated
        self.time = time
        self.action = action
        self.decision = Self.safeDecision(decision)
        self.durationMilliseconds = max(0, min(durationMilliseconds, 120_000))
        self.hint = hint
    }

    private static let knownDecisions: Set<String> = [
        "allowed", "invalid_request", "unknown_connection", "paused", "incomplete_target",
        "wrong_operation", "no_valid_grant", "capability_disabled", "missing_credential",
        "local_state_unavailable", "service_unavailable", "unsupported_statement", "where_required",
        "invalid_query", "unsupported_database", "credential_unavailable", "connection_failed",
        "database_connection_failed", "database_query_failed", "postgres_driver_unavailable",
        "session_mismatch", "target_changed", "command_mismatch", "row_count_mismatch",
        "invalid_spring_location", "invalid_spring_binding", "unsupported_credential_format", "undeclared_spring_source",
        "spring_config_unverified", "port_in_use", "port_check_failed",
        "idempotency_conflict", "invalid_project_scope", "execution_unknown", "execution_not_found", "launch_cancelled",
        "commit_failed", "commit_unknown", "launch_failed", "launch_not_confirmed",
        "invalid_target_config", "target_not_found", "ambiguous_target", "query_failed", "other_error", "invalid_parameters",
        "sqlserver_driver_unavailable", "unsupported_type", "read_scope_denied", "unsafe_permissions",
        "query_timeout", "connection_timeout", "query_cancelled", "lock_timeout", "deadlock",
        "connection_lost", "cell_too_large", "row_too_large", "response_too_large", "unexpected_result",
        "authentication_failed", "object_unavailable", "database_denied",
        "certificate_invalid", "certificate_untrusted", "certificate_mismatch", "certificate_unavailable",
        "certificate_name_mismatch", "certificate_expired", "certificate_not_yet_valid",
        "tls_handshake_failed", "network_failed", "connection_refused", "dns_failed"
    ]

    private static func safeDecision(_ value: String) -> String {
        knownDecisions.contains(value) ? value : "other_error"
    }

    var summary: String {
        let timestamp = time.formatted(date: .abbreviated, time: .standard)
        let syntax = hint.map { " · \($0.label)" } ?? ""
        let stats = returnedRows.map { " · \($0) 行 · \(responseBytes ?? 0) B" } ?? ""
        let trace = action == .databaseRead ? " · \(id.uuidString)" : ""
        let guidance = SQLServerRead.guidance[decision].map { " · " + $0 } ?? ""
        return "\(timestamp) · \(action.label) · \(decision)\(syntax) · \(durationMilliseconds) ms\(guidance)"
            + stats + (truncated == true ? " · 已截断" : "") + trace
    }
}

struct DiagnosticLog: Sendable {
    let directory: URL
    static let local = Self(directory: PermitFile.local.directory.appending(path: "Diagnostics", directoryHint: .isDirectory))
    private var file: URL { directory.appending(path: "events.json", directoryHint: .notDirectory) }
    private let maxEntries = 300
    private let maxBytes = 262_144

    func record(_ event: DiagnosticEntry) throws {
        try withFile(create: true, exclusive: true) { fd in
            var events = try decode(fd)
            events.append(event)
            try replace(fd, with: Array(events.suffix(maxEntries)))
        }
    }

    func recent() throws -> [DiagnosticEntry] {
        try withFile(create: false, exclusive: false) { fd in
            guard fd >= 0 else { return [] }
            return Array(try decode(fd).reversed())
        }
    }

    func clear() throws {
        try withFile(create: true, exclusive: true) { fd in
            try replace(fd, with: [])
        }
    }

    private func withFile<T>(create: Bool, exclusive: Bool, _ body: (Int32) throws -> T) throws -> T {
        if create {
            guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else { throw DiagnosticLogError.unavailable }
        }
        var directoryInfo = stat()
        if lstat(directory.path, &directoryInfo) != 0 {
            if !create && errno == ENOENT { return try body(-1) }
            throw DiagnosticLogError.unavailable
        }
        guard directoryInfo.st_mode & S_IFMT == S_IFDIR, directoryInfo.st_uid == geteuid(),
              directoryInfo.st_mode & 0o777 == 0o700 else { throw DiagnosticLogError.unsafeFile }
        let flags = (exclusive ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC | (create ? O_CREAT : 0)
        let fd = open(file.path, flags, 0o600)
        if fd < 0 {
            if !create && errno == ENOENT { return try body(-1) }
            throw DiagnosticLogError.unavailable
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600 else {
            throw DiagnosticLogError.unsafeFile
        }
        guard flock(fd, exclusive ? LOCK_EX : LOCK_SH) == 0 else { throw DiagnosticLogError.unavailable }
        defer { flock(fd, LOCK_UN) }
        return try body(fd)
    }

    private func decode(_ fd: Int32) throws -> [DiagnosticEntry] {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size <= maxBytes,
              lseek(fd, 0, SEEK_SET) >= 0 else { throw DiagnosticLogError.unavailable }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        if data.isEmpty { return [] }
        guard let events = try? JSONDecoder().decode([DiagnosticEntry].self, from: data) else {
            throw DiagnosticLogError.invalidData
        }
        return events
    }

    private func replace(_ fd: Int32, with events: [DiagnosticEntry]) throws {
        let data = try JSONEncoder().encode(events)
        guard data.count <= maxBytes, ftruncate(fd, 0) == 0, lseek(fd, 0, SEEK_SET) >= 0 else {
            throw DiagnosticLogError.unavailable
        }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw DiagnosticLogError.unavailable }
                offset += written
            }
        }
        guard fsync(fd) == 0 else { throw DiagnosticLogError.unavailable }
    }
}

enum DiagnosticLogError: LocalizedError {
    case unavailable, unsafeFile, invalidData

    var errorDescription: String? {
        switch self {
        case .unavailable: "诊断日志暂时不可用。"
        case .unsafeFile: "诊断日志的文件权限不安全，已停止读取。"
        case .invalidData: "诊断日志内容损坏，可在日志面板中清空后重新记录。"
        }
    }
}
