import Darwin
import Foundation

// Only the desktop app owns a listener. Each request uses a new local connection.
private enum ServiceRequest: Codable {
    case check(Data)
    case program(ProgramRequest)
    case probe(connection: String, purpose: String)
    case mutation(MutationRequest)
    case databaseRead(connection: String, purpose: String, sql: String)

    var diagnosticAction: DiagnosticAction {
        switch self {
        case .check: .permitCheck
        case .program(let request): request.command == nil ? .programCheck : .programRun
        case .probe: .databaseProbe
        case .mutation(let input): input.operation == .write ? .databaseWrite : .databaseDDL
        case .databaseRead: .databaseRead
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

    func databaseRead(connection: String, purpose: String, sql: String) throws -> [String: Any] {
        let reply = try send(.databaseRead(connection: connection, purpose: purpose, sql: sql))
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
        guard let code = reply["decision"] as? String else { throw IPC.unavailable }
        guard code == "allowed" else { throw DatabaseReadError(code) }
        if reply["launchLocally"] as? Bool == true {
            guard !request.sources.isEmpty, request.sources.allSatisfy(\.requestsLocalRedis),
                  reply["pid"] == nil, reply["count"] as? Int == request.sources.count else { throw IPC.unavailable }
            return ["decision": code, "count": request.sources.count, "launchLocally": true]
        }
        if request.command != nil {
            guard let pid = reply["pid"] as? Int, pid > 0 else { throw IPC.unavailable }
            return ["decision": code, "pid": pid]
        }
        guard let count = reply["count"] as? Int, count == request.sources.count else { throw IPC.unavailable }
        return ["decision": code, "count": count]
    }

    private func send(_ request: ServiceRequest) throws -> [String: Any] {
        var mutationSent = false
        do {
            try IPC.validate(directory)
            let fd = try IPC.socket()
            defer { close(fd) }
            try IPC.configure(fd, timeout: 30)
            try IPC.address(directory) { Darwin.connect(fd, $0, $1) }
            try IPC.verifyPeer(fd)
            try IPC.write(JSONEncoder().encode(request), to: fd, limit: IPC.requestLimit)
            if case .mutation = request { mutationSent = true }
            guard shutdown(fd, SHUT_WR) == 0,
                  let reply = try JSONSerialization.jsonObject(with: IPC.read(fd, limit: IPC.replyLimit))
                    as? [String: Any] else { throw IPC.unavailable }
            return reply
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
             try ProgramLaunch().perform($0)
         },
         probe: @escaping @Sendable (String, String) throws -> [String: Any] = {
             try DatabaseRead().probe(connection: $0, purpose: $1)
         },
         mutate: @escaping @Sendable (MutationRequest) throws -> [String: Any] = {
             try DatabaseRead().mutate($0)
         },
         read: @escaping @Sendable (String, String, String) throws -> [String: Any] = {
             try DatabaseRead().run(connection: $0, purpose: $1, sql: $2)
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
                    let request = try JSONDecoder().decode(ServiceRequest.self, from: IPC.read(peer, limit: IPC.requestLimit))
                    let startedAt = Date()
                    let startedUptime = ProcessInfo.processInfo.systemUptime
                    let reply: [String: Any]
                    do {
                        switch request {
                        case .program(let request):
                            reply = try program(request)
                        case .check(let input):
                            reply = ["decision": check(input).rawValue]
                        case .probe(let alias, let purpose):
                            reply = try probe(alias, purpose)
                        case .mutation(let input):
                            reply = try mutate(input)
                        case .databaseRead(let alias, let purpose, let sql):
                            reply = try read(alias, purpose, sql)
                        }
                    } catch let error as DatabaseReadError {
                        reply = ["decision": error.code]
                    } catch {
                        reply = ["decision": "query_failed"]
                    }
                    let decision = reply["decision"] as? String ?? "other_error"
                    let duration = Int((ProcessInfo.processInfo.systemUptime - startedUptime) * 1_000)
                    try? diagnostics.record(DiagnosticEntry(
                        time: startedAt, action: request.diagnosticAction, decision: decision,
                        durationMilliseconds: duration, hint: request.diagnosticHint(decision: decision)
                    ))
                    try IPC.write(JSONSerialization.data(withJSONObject: reply), to: peer, limit: IPC.replyLimit)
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

    static func read(_ fd: Int32, limit: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count == 0 { return data }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, data.count + count <= limit else { throw unavailable }
            data.append(contentsOf: buffer.prefix(count))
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
