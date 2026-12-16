import Darwin
import Foundation
import Synchronization

struct ReadRequest: Codable, Sendable {
    struct Parameter: Codable, Sendable {
        let name: String
        let type: String
        let value: String?
    }

    let connection: String
    let purpose: String
    let sql: String
    let parameters: [Parameter]
    let id: UUID

    init(_ arguments: [String: Any]) throws {
        let invalid = DatabaseReadError("invalid_request")
        guard Set(arguments.keys).isSubset(of: ["connection", "purpose", "sql", "parameters"]),
              let alias = arguments["connection"] as? String, !alias.isEmpty,
              let purpose = (arguments["purpose"] ?? "check") as? String, !purpose.isEmpty,
              let sql = arguments["sql"] as? String,
              let values = (arguments["parameters"] ?? []) as? [[String: Any]], values.count <= 64
        else { throw invalid }
        self.connection = alias
        self.purpose = purpose
        self.sql = sql
        self.id = UUID()
        parameters = try values.map { value in
            guard Set(value.keys) == ["name", "type", "value"], let name = value["name"] as? String,
                  let type = value["type"] as? String, value["value"] is String || value["value"] is NSNull
            else { throw DatabaseReadError("invalid_parameters") }
            return Parameter(name: name, type: type, value: value["value"] as? String)
        }
    }
}

// A read keeps the write half of its IPC socket open until completion or cancellation.
final class ReadCancellation: Sendable {
    private struct State { var fd: Int32?; var cancelled = false }
    private let state = Mutex(State())

    func attach(_ fd: Int32) throws {
        try state.withLock {
            if $0.cancelled { throw DatabaseReadError("query_cancelled") }
            $0.fd = fd
        }
    }
    func detach() { state.withLock { $0.fd = nil } }
    func cancel() {
        state.withLock {
            $0.cancelled = true
            if let fd = $0.fd { shutdown(fd, SHUT_WR) }
        }
    }
}

struct SQLServerRead {
    static let guidance = [
        "certificate_untrusted": "请管理员核对证书链。内部证书可在 Komo 编辑该连接，导入并独立核对服务器公钥证书。",
        "certificate_name_mismatch": "请核对服务器证书中的主机名与目标，勿关闭校验。",
        "certificate_invalid": "证书校验失败。请管理员核对证书链、主机名及有效期。内部证书可在 Komo 编辑连接时导入并核对。",
        "certificate_mismatch": "固定证书校验失败。请管理员核实证书是否轮换，确认新指纹前停止连接。",
        "certificate_expired": "固定的服务器证书已过期，请核对并导入新证书。",
        "certificate_not_yet_valid": "证书尚未生效，请核对有效期与本机时间。",
        "certificate_unavailable": "无法准备本机证书文件，请检查临时存储。",
        "tls_handshake_failed": "TLS 握手失败，请检查服务器加密配置与协议兼容性。",
        "network_failed": "网络连接失败，请检查网络和目标可达性。",
        "dns_failed": "无法解析服务器名称，请检查网络和名称解析。",
        "connection_refused": "服务器拒绝建立连接，请核对服务监听状态。",
        "authentication_failed": "数据库登录失败，请在 Komo 核对已登记凭据和账号状态。",
        "database_denied": "数据库拒绝访问，请管理员核对目标库及账号权限。"
    ]

    var executable = Bundle.main.url(forResource: "KomoSql", withExtension: nil, subdirectory: "SQLServer")

    func run(_ input: ReadRequest, target: ConnectionTarget, certificate: Data? = nil, password: () throws -> String,
             validate: () throws -> Void, cancelled: () -> Bool) throws -> [String: Any] {
        guard let executable else { throw DatabaseReadError("sqlserver_driver_unavailable") }
        guard let parts = URLComponents(string: "tcp://\(target.address)"), let host = parts.host,
              target.isComplete, host.range(of: #"^[a-zA-Z0-9._-]+$|^\[[0-9a-fA-F:]+\]$"#,
                  options: .regularExpression) != nil else { throw DatabaseReadError("incomplete_target") }
        let pin = try certificate.map { try ServerCertificate(data: $0) }
        try pin?.validate()
        let worker = Process()
        worker.executableURL = executable
        worker.currentDirectoryURL = executable.deletingLastPathComponent()
        worker.environment = ["DOTNET_EnableDiagnostics": "0", "DOTNET_MULTILEVEL_LOOKUP": "0"]
        let incoming = Pipe(), outgoing = Pipe()
        worker.standardInput = incoming
        worker.standardOutput = outgoing
        worker.standardError = FileHandle.nullDevice
        let writer = incoming.fileHandleForWriting
        let reader = outgoing.fileHandleForReading
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw DatabaseReadError("query_failed") }
        do { try worker.run() } catch { throw DatabaseReadError("sqlserver_driver_unavailable") }
        defer {
            try? writer.close()
            try? reader.close()
            if worker.isRunning { worker.terminate() }
        }

        func send(_ data: Data) throws {
            try writer.write(contentsOf: data + [10])
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 21
        func line() throws -> Data {
            var buffer = Data()
            var bytes = [UInt8](repeating: 0, count: 8192)
            while buffer.count <= 65_536 {
                if cancelled() { throw DatabaseReadError("query_cancelled") }
                if ProcessInfo.processInfo.systemUptime >= deadline { throw DatabaseReadError("query_timeout") }
                var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let n = poll(&fd, 1, 100)
                if n == 0 || (n < 0 && errno == EINTR) { continue }
                guard n > 0 else { throw DatabaseReadError("query_failed") }
                // Each side waits for the other between stages. Read only currently available bytes.
                let count = Darwin.read(reader.fileDescriptor, &bytes, bytes.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw DatabaseReadError("query_failed") }
                buffer.append(contentsOf: bytes.prefix(count))
                if buffer.last == 10 { return buffer.dropLast() }
            }
            throw DatabaseReadError("response_too_large")
        }
        struct Query: Encodable { let sql: String; let parameters: [ReadRequest.Parameter]; let pinned: Bool }
        try send(JSONEncoder().encode(Query(sql: input.sql, parameters: input.parameters, pinned: pin != nil)))
        var response = try line()
        var authorized = false
        if response == Data("connect".utf8) || response == Data("connectPinned".utf8) {
            guard (pin != nil) == (response == Data("connectPinned".utf8)) else {
                throw DatabaseReadError("sqlserver_driver_unavailable")
            }
            try validate()
            let secret = try password()
            try validate()
            var destination: [String: Any] = [
                "host": host, "port": parts.port ?? 1433, "database": target.resource,
                "account": target.account, "password": secret
            ]
            if let pin { destination["certificate"] = pin.der.base64EncodedString() }
            try send(JSONSerialization.data(withJSONObject: destination))
            response = try line()
            if response == Data("execute".utf8) {
                try validate()
                try send(Data("ok".utf8))
                authorized = true
                response = try line()
            }
        }
        guard var page = try JSONSerialization.jsonObject(with: response) as? [String: Any],
              let decision = page["decision"] as? String else { throw DatabaseReadError("query_failed") }
        guard decision == "allowed" else { throw DatabaseReadError(decision) }
        guard authorized, let rows = page["rows"] as? [[Any]], rows.count <= DatabaseRead.rowLimit,
              page["returnedRows"] as? Int == rows.count, page["truncated"] is Bool else {
            throw DatabaseReadError("unexpected_result")
        }
        try validate()
        page["requestId"] = input.id.uuidString
        return page
    }
}
