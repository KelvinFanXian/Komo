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
    var executable = Bundle.main.url(forResource: "KomoSql", withExtension: nil, subdirectory: "SQLServer")

    func run(_ input: ReadRequest, target: ConnectionTarget, password: () throws -> String,
             validate: () throws -> Void, cancelled: () -> Bool) throws -> [String: Any] {
        guard let executable else { throw DatabaseReadError("sqlserver_driver_unavailable") }
        guard let parts = URLComponents(string: "tcp://\(target.address)"), let host = parts.host,
              target.isComplete, host.range(of: #"^[a-zA-Z0-9._-]+$|^\[[0-9a-fA-F:]+\]$"#,
                  options: .regularExpression) != nil else { throw DatabaseReadError("incomplete_target") }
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
        struct Query: Encodable { let sql: String; let parameters: [ReadRequest.Parameter] }
        try send(JSONEncoder().encode(Query(sql: input.sql, parameters: input.parameters)))
        var response = try line()
        var authorized = false
        if response == Data("connect".utf8) {
            try validate()
            let secret = try password()
            try validate()
            try send(JSONSerialization.data(withJSONObject: [
                "host": host, "port": parts.port ?? 1433, "database": target.resource,
                "account": target.account, "password": secret
            ]))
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
