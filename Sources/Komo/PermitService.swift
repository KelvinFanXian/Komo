import Darwin
import Foundation

// Only the desktop app owns a listener. Each request uses a new local connection.
private enum ServiceRequest: Codable {
    case check(Data)
    case program(ProgramRequest)
    case programQuery(ProgramQuery)
    case probe(connection: String, purpose: String)
    case mutation(MutationRequest)
    case databaseRead(connection: String, purpose: String, sql: String)
    case readPage(ReadRequest)

    var diagnosticAction: DiagnosticAction {
        switch self {
        case .check: .permitCheck
        case .program(let request): request.command == nil ? .programCheck : .programRun
        case .programQuery(.history): .programHistory
        case .programQuery(.cancel): .programCancel
        case .programQuery: .programStatus
        case .probe: .databaseProbe
        case .mutation(let input): input.operation == .write ? .databaseWrite : .databaseDDL
        case .databaseRead, .readPage: .databaseRead
        }
    }

    func diagnosticHint(decision: String) -> DiagnosticHint? {
        guard decision != "allowed", case .mutation(let input) = self else { return nil }
        return DiagnosticHint.classify(input.sql)
    }
}

struct PermitServiceClient {
    var directory = PermitService.directory

    func check(_ input: Data) -> PermitDecision {
        guard let reply = try? send(.check(input)), let code = reply["decision"] as? String,
              let decision = PermitDecision(rawValue: code) else { return .serviceUnavailable }
        return decision
    }

    func databaseRead(_ input: ReadRequest) throws -> [String: Any] {
        try databaseRead(input, cancellation: ReadCancellation())
    }

    func databaseRead(_ input: ReadRequest, cancellation: ReadCancellation) throws -> [String: Any] {
        let reply = try send(.readPage(input), cancellation: cancellation)
        guard let code = reply["decision"] as? String else { throw IPC.unavailable }
        guard code == PermitDecision.allowed.rawValue else { throw DatabaseReadError(code) }
        return reply
    }

    func mutate(_ input: MutationRequest) throws -> [String: Any] {
        let reply = try send(.mutation(input))
        guard let code = reply["decision"] as? String else { throw DatabaseReadError("commit_unknown") }
        guard code == "allowed" else { throw DatabaseReadError(code) }
        guard reply["committed"] as? Bool == true, let command = reply["command"] as? String else {
            throw DatabaseReadError("commit_unknown")
        }
        var result: [String: Any] = ["decision": code, "committed": true, "command": command]
        if input.operation == .write {
            guard let rows = reply["affectedRows"] as? Int, rows >= 0 else { throw DatabaseReadError("commit_unknown") }
            result["affectedRows"] = rows
        }
        return result
    }

    func probe(connection: String, purpose: String) throws -> [String: Any] {
        let reply = try send(.probe(connection: connection, purpose: purpose))
        guard let code = reply["decision"] as? String else { throw IPC.unavailable }
        guard code == "allowed" && reply["connected"] as? Bool == true else { throw DatabaseReadError(code) }
        return reply
    }

    func program(_ request: ProgramRequest) throws -> [String: Any] {
        let reply = try send(.program(request))
        let ignored = request.sources.filter { $0.kind == .redis }.count
        func message(_ result: [String: Any]) -> [String: Any] {
            guard ignored > 0 else { return result }
            var value = result
            value["ignoredRedisCount"] = ignored
            value["nextAction"] = "Redis 由项目自管，未校验或注入 Redis 凭据。不代表已有 Redis 直接访问许可。"
            if value["count"] != nil { value["count"] = request.sources.count - ignored }
            return value
        }
        guard let code = reply["decision"] as? String else { throw IPC.unavailable }
        if request.command != nil, reply["executionId"] != nil {
            var record = try execution(reply)
            guard record["result"] as? String == code else { throw IPC.unavailable }
            record["decision"] = code
            return message(record)
        }
        if let raw = reply["sourceDecisions"] {
            guard request.command == nil, let codes = raw as? [String], codes.count == request.sources.count,
                  (1...16).contains(codes.count) else { throw IPC.unavailable }
            let checks = codes.compactMap(ProgramSourceCheck.init(rawValue:))
            guard checks.count == codes.count, checks.first(where: \.blocksLaunch)?.rawValue == code else {
                throw IPC.unavailable
            }
            let issues = (reply["sourceIssues"] as? [String] ?? []).map { ProgramIssue(rawValue: $0) }
            throw DatabaseReadError(code, checks: checks, issues: issues)
        }
        guard code == "allowed" else { throw DatabaseReadError(code) }
        if reply["launchLocally"] as? Bool == true {
            guard !request.sources.isEmpty, request.sources.allSatisfy({ $0.kind == .redis }),
                  reply["pid"] == nil, reply["count"] as? Int == request.sources.count else { throw IPC.unavailable }
            return message(["decision": code, "count": request.sources.count, "launchLocally": true])
        }
        if request.command != nil {
            guard let pid = reply["pid"] as? Int, pid > 0 else { throw IPC.unavailable }
            return message(["decision": code, "pid": pid])
        }
        guard let count = reply["count"] as? Int, count == request.sources.count else { throw IPC.unavailable }
        return message(["decision": code, "count": count])
    }

    private func execution(_ raw: [String: Any]) throws -> [String: Any] {
        guard let id = raw["executionId"] as? String, UUID(uuidString: id) != nil,
              let status = raw["status"] as? String, ProgramRuns.State(rawValue: status) != nil,
              let result = raw["result"] as? String, result.wholeMatch(of: /[a-z_]{1,64}/) != nil else {
            throw IPC.unavailable
        }
        var value: [String: Any] = ["executionId": id, "status": status, "result": result]
        for key in ["createdAt", "updatedAt"] {
            guard let date = raw[key] as? String, let parsed = try? Date(date, strategy: .iso8601) else { throw IPC.unavailable }
            value[key] = parsed.ISO8601Format()
        }
        if let pid = raw["pid"] as? Int, pid > 0 { value["pid"] = pid }
        if let code = raw["exitCode"] as? Int { value["exitCode"] = code }
        if let listener = raw["listener"] as? String, ["listening", "unconfirmed"].contains(listener) {
            value["listener"] = listener
            value["nextAction"] = listener == "listening" ? "已监听，仍须核对应用健康和实际业务环境。" : "进程已启动，服务尚未确认就绪。不要重复启动。"
        }
        if raw["replayed"] as? Bool == true { value["replayed"] = true }
        if let reason = raw["reason"] as? String, ProgramIssue(rawValue: reason) != nil { value["reason"] = reason }
        if let rawFailure = raw["startupFailure"] as? String, let failure = JavaFailure(rawValue: rawFailure) {
            value["stage"] = "startup"
            value["startupFailure"] = failure.rawValue
            value["nextAction"] = failure.hint
        }
        if result == "invalid_spring_location" {
            value["stage"] = "validation"
            value["field"] = "command.spring.config.additional-location"
            value["nextAction"] = "附加配置必须为项目内存在的普通 YAML 或 properties 文件。检查路径、链接及重复项，不要删除保护配置。"
        } else if result == "invalid_project_scope" {
            value["stage"] = "validation"
            value["nextAction"] = "未进入确认。检查项目目录、程序入口和启动参数，不能靠重新授权解决。"
        } else if result == "port_in_use" {
            value["stage"] = "validation"
            value["nextAction"] = JavaFailure.port.hint
        } else if result == "launch_not_confirmed" {
            value["stage"] = "confirmation"
            value["nextAction"] = "未启动。确认用户意愿后才可再次发起，不自动重试。"
        } else if result == "invalid_spring_binding" {
            value["stage"] = "validation"
            value["nextAction"] = "核对登记连接和注入方式。动态源名称须唯一且指定一个主源。"
        }
        return value
    }

    func programQuery(_ query: ProgramQuery) throws -> [String: Any] {
        let reply = try send(.programQuery(query))
        guard let code = reply["decision"] as? String else { throw IPC.unavailable }
        guard code == "allowed" else { throw DatabaseReadError(code) }
        if case .history(let limit) = query {
            guard let entries = reply["executions"] as? [[String: Any]], entries.count <= limit else { throw IPC.unavailable }
            return ["decision": code, "executions": try entries.map(execution)]
        }
        var result = try execution(reply)
        result["decision"] = code
        return result
    }

    private func send(_ request: ServiceRequest, cancellation: ReadCancellation? = nil) throws -> [String: Any] {
        var mutationSent = false
        do {
            try IPC.validate(directory)
            let fd = try IPC.socket()
            defer { cancellation?.detach(); close(fd) }
            try IPC.configure(fd, timeout: 30)
            try IPC.address(directory) { Darwin.connect(fd, $0, $1) }
            try IPC.verifyPeer(fd)
            try IPC.write(JSONEncoder().encode(request), to: fd, limit: IPC.requestLimit)
            if case .mutation = request { mutationSent = true }
            if let cancellation {
                try IPC.write(Data([10]), to: fd, limit: 1)
                try cancellation.attach(fd)
            } else if shutdown(fd, SHUT_WR) != 0 { throw IPC.unavailable }
            guard let reply = try JSONSerialization.jsonObject(with: IPC.read(fd, limit: IPC.replyLimit))
                    as? [String: Any] else { throw IPC.unavailable }
            return reply
        } catch let error as DatabaseReadError where error.code == "query_cancelled" {
            throw error
        } catch {
            if mutationSent { throw DatabaseReadError("commit_unknown") }
            throw IPC.unavailable
        }
    }
}

final class PermitService {
    static var directory: String { "/private/tmp/komo-\(geteuid())" }
    private let listener: DispatchSourceRead
    private let directoryFD: Int32
    private let path: String

    static func evaluate(_ input: Data, file: PermitFile = .local, now: Date = Date(),
                         credentialExists: (UUID) -> Bool = PermitKeychain.exists) -> PermitDecision {
        guard let request = try? JSONDecoder().decode(PermitRequest.self, from: input) else { return .invalidRequest }
        guard let registry = try? file.load() else { return .localStateUnavailable }
        return registry.decision(for: request, at: now, credentialExists: credentialExists)
    }

    init(directory: String = PermitService.directory,
         check: @escaping @Sendable (Data) -> PermitDecision = { PermitService.evaluate($0) },
         program: @escaping @Sendable (ProgramRequest) throws -> [String: Any] = {
             try ProgramRuns.shared.run($0)
         },
         programQuery: @escaping @Sendable (ProgramQuery) throws -> [String: Any] = {
             try ProgramRuns.shared.query($0)
         },
         probe: @escaping @Sendable (String, String) throws -> [String: Any] = {
             try DatabaseRead().probe(connection: $0, purpose: $1)
         },
         mutate: @escaping @Sendable (MutationRequest) throws -> [String: Any] = {
             try DatabaseRead().mutate($0)
         },
         read: @escaping @Sendable (ReadRequest, () -> Bool) throws -> [String: Any] = {
             try DatabaseRead().run($0, cancelled: $1)
         }, diagnostics: DiagnosticLog = .local) throws {
        guard mkdir(directory, 0o700) == 0 || errno == EEXIST else { throw IPC.unavailable }
        try IPC.validate(directory)
        let lock = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else { throw IPC.unavailable }
        var started = false
        defer { if !started { close(lock) } }
        // Never detach another running instance. Remove only a stale socket under the lock.
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw IPC.unavailable }
        let path = directory + IPC.suffix
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid(),
                  unlink(path) == 0 else { throw IPC.unavailable }
        } else if errno != ENOENT { throw IPC.unavailable }

        let fd = try IPC.socket()
        defer { if !started { close(fd) } }
        try IPC.address(directory) { Darwin.bind(fd, $0, $1) }
        guard chmod(path, 0o600) == 0, listen(fd, 8) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw IPC.unavailable }
        self.directoryFD = lock
        self.path = path
        let slots = DispatchSemaphore(value: 4)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "Komo.permits"))
        source.setCancelHandler { close(fd) }
        source.setEventHandler {
            let peer = accept(fd, nil, nil)
            guard peer >= 0 else { return }
            guard slots.wait(timeout: .now()) == .success else { close(peer); return }
            DispatchQueue.global(qos: .userInitiated).async {
                defer { close(peer); slots.signal() }
                do {
                    try IPC.configure(peer, timeout: 3)
                    try IPC.verifyPeer(peer)
                    let request = try JSONDecoder().decode(ServiceRequest.self, from: IPC.read(peer, limit: IPC.requestLimit, framed: true))
                    let startedAt = Date()
                    let startedUptime = ProcessInfo.processInfo.systemUptime
                    let reply: [String: Any]
                    do {
                        switch request {
                        case .programQuery(let query):
                            reply = try programQuery(query)
                        case .program(let request):
                            reply = try program(request)
                        case .check(let input):
                            reply = ["decision": check(input).rawValue]
                        case .probe(let alias, let purpose):
                            reply = try probe(alias, purpose)
                        case .mutation(let input):
                            reply = try mutate(input)
                        case .databaseRead(let alias, let purpose, let sql):
                            reply = try read(ReadRequest(["connection": alias, "purpose": purpose, "sql": sql]), { false })
                        case .readPage(let input):
                            reply = try read(input) {
                                var watcher = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
                                return poll(&watcher, 1, 0) > 0
                            }
                        }
                    } catch let error as DatabaseReadError {
                        if error.checks.isEmpty {
                            reply = ["decision": error.code]
                        } else {
                            reply = ["decision": error.code, "sourceDecisions": error.checks.map(\.rawValue),
                                     "sourceIssues": error.issues.map { $0?.rawValue ?? "" }]
                        }
                    } catch {
                        reply = ["decision": "query_failed"]
                    }
                    let decision = reply["decision"] as? String ?? "other_error"
                    let payload = try JSONSerialization.data(withJSONObject: reply)
                    var trace: UUID?
                    if case .readPage(let input) = request { trace = input.id }
                    let duration = Int((ProcessInfo.processInfo.systemUptime - startedUptime) * 1_000)
                    try? diagnostics.record(DiagnosticEntry(
                        time: startedAt, action: request.diagnosticAction, decision: decision,
                        durationMilliseconds: duration, hint: request.diagnosticHint(decision: decision),
                        requestID: trace, returnedRows: reply["returnedRows"] as? Int,
                        responseBytes: trace == nil ? nil : payload.count, truncated: reply["truncated"] as? Bool
                    ))
                    try IPC.write(payload, to: peer, limit: IPC.replyLimit)
                } catch {
                    // Closing the socket without a reply always fails closed. Never log request data.
                }
            }
        }
        self.listener = source
        started = true
        source.resume()
    }

    deinit {
        listener.cancel()
        unlink(path)
        close(directoryFD)
    }
}

private enum IPC {
    static let suffix = "/permit.sock"
    static let requestLimit = 262_144
    static let replyLimit = 1_048_576
    static let unavailable = DatabaseReadError(PermitDecision.serviceUnavailable.rawValue)

    static func validate(_ directory: String) throws {
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else { throw unavailable }
    }

    static func socket() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw unavailable }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { close(fd); throw unavailable }
        return fd
    }

    static func address(_ directory: String, action: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array((directory + suffix).utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw unavailable }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let status = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                action($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard status == 0 else { throw unavailable }
    }

    static func configure(_ fd: Int32, timeout: Int) throws {
        var enabled: Int32 = 1
        var duration = timeval(tv_sec: timeout, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, 0) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &duration, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &duration, size) == 0 else { throw unavailable }
    }

    // Both ends must belong to this user and run the same Komo executable.
    static func verifyPeer(_ fd: Int32) throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        var path = [CChar](repeating: 0, count: 4096)
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0,
              proc_pidpath(pid, &path, UInt32(path.count)) > 0,
              let executable = Bundle.main.executableURL,
              URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
                .resolvingSymlinksInPath() == executable.resolvingSymlinksInPath() else { throw unavailable }
    }

    static func read(_ fd: Int32, limit: Int, framed: Bool = false) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count == 0 { return data }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, data.count + count <= limit else { throw unavailable }
            data.append(contentsOf: buffer.prefix(count))
            if framed && data.last == 10 { return data }
        }
    }

    static func write(_ data: Data, to fd: Int32, limit: Int) throws {
        guard data.count <= limit else { throw unavailable }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = send(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw unavailable }
                offset += count
            }
        }
    }
}
