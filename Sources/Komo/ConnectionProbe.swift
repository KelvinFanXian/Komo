import Darwin
import Foundation

/// A probe never accepts SQL or command text. The desktop service owns the entire session.
extension DatabaseRead {
    typealias Probe = (ConnectionTarget, String, () throws -> Void) throws -> Void

    func probe(connection: String, purpose: String,
               connect: Probe = ConnectionProbe.connect) throws -> [String: Any] {
        let request = PermitRequest(connection: connection, operation: .read, purpose: purpose)
        let registered = try authorizedConnection(request)
        let target = registered.target
        guard target.kind == .mysql || target.kind == .redis else { throw DatabaseReadError("unsupported_database") }
        guard let id = registered.credentialID, let password = try? readCredential(id) else {
            throw DatabaseReadError("credential_unavailable")
        }
        try revalidate(registered, request: request)
        try connect(target, password) { try revalidate(registered, request: request) }
        try revalidate(registered, request: request)
        return ["decision": "allowed", "connected": true]
    }
}

private enum ConnectionProbe {
    private static let failed = DatabaseReadError("connection_failed")

    static func connect(_ target: ConnectionTarget, password: String, check: () throws -> Void) throws {
        guard let url = URLComponents(string: "database://\(target.address)"),
              var host = url.host, !host.utf8.contains(0), !host.isEmpty else { throw failed }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        let port = url.port ?? target.kind.defaultPort
        switch target.kind {
        case .mysql: try mysql(host, port, target, password, check)
        case .redis: try redis(host, port, target, password, check)
        default: throw DatabaseReadError("unsupported_database")
        }
    }

    private static func mysql(_ host: String, _ port: Int, _ target: ConnectionTarget,
                              _ password: String, _ check: () throws -> Void) throws {
        typealias Initialize = @convention(c) (OpaquePointer?) -> OpaquePointer?
        typealias Option = @convention(c) (OpaquePointer, Int32, UnsafeRawPointer) -> Int32
        typealias CString = UnsafePointer<CChar>
        typealias Connect = @convention(c) (OpaquePointer, CString, CString, CString, CString,
                                           UInt32, CString?, UInt) -> OpaquePointer?
        typealias Ping = @convention(c) (OpaquePointer) -> Int32
        typealias Close = @convention(c) (OpaquePointer) -> Void
        let driver = try ClientLibrary.mysql.get()
        let initialize = try driver.symbol("mysql_init", Initialize.self)
        let endThread = try driver.symbol("mysql_thread_end", (@convention(c) () -> Void).self)
        let option = try driver.symbol("mysql_options", Option.self)
        let connect = try driver.symbol("mysql_real_connect", Connect.self)
        let ping = try driver.symbol("mysql_ping", Ping.self)
        let close = try driver.symbol("mysql_close", Close.self)
        guard let session = initialize(nil) else { throw failed }
        defer {
            close(session)
            endThread()
        }

        // mysql_option: connect/read/write timeouts, TCP even for localhost, disable LOCAL INFILE.
        var timeout: UInt32 = 5
        var tcp: UInt32 = 1
        var disabled: UInt32 = 0
        guard option(session, 0, &timeout) == 0, option(session, 11, &timeout) == 0,
              option(session, 12, &timeout) == 0, option(session, 9, &tcp) == 0,
              option(session, 8, &disabled) == 0 else { throw failed }
        try check()
        guard connect(session, host, target.account, password, target.resource, UInt32(port), nil, 0) != nil else {
            throw failed
        }
        try check()
        guard ping(session) == 0 else { throw failed }
    }

    private static func redis(_ host: String, _ port: Int, _ target: ConnectionTarget,
                              _ password: String, _ check: () throws -> Void) throws {
        typealias Connect = @convention(c) (UnsafePointer<CChar>, Int32, timeval) -> OpaquePointer?
        typealias Timeout = @convention(c) (OpaquePointer, timeval) -> Int32
        typealias Command = @convention(c) (OpaquePointer, Int32, UnsafePointer<UnsafePointer<CChar>?>,
                                           UnsafePointer<Int>?) -> UnsafeMutableRawPointer?
        typealias Free = @convention(c) (OpaquePointer) -> Void
        typealias Release = @convention(c) (UnsafeMutableRawPointer) -> Void
        let driver = try ClientLibrary.redis.get()
        let connect = try driver.symbol("redisConnectWithTimeout", Connect.self)
        let timeout = try driver.symbol("redisSetTimeout", Timeout.self)
        let command = try driver.symbol("redisCommandArgv", Command.self)
        let free = try driver.symbol("redisFree", Free.self)
        let release = try driver.symbol("freeReplyObject", Release.self)
        let duration = timeval(tv_sec: 5, tv_usec: 0)
        try check()
        guard let session = connect(host, Int32(port), duration) else { throw failed }
        defer { free(session) }
        guard timeout(session, duration) == 0 else { throw failed }

        func status(_ arguments: [String]) throws {
            try check()
            let strings = arguments.map { strdup($0) }
            defer { strings.forEach { Darwin.free($0) } }
            let argv = strings.map { $0.map { UnsafePointer($0) } }
            guard !argv.contains(where: { $0 == nil }),
                  let reply = command(session, Int32(argv.count), argv, nil) else { throw failed }
            defer { release(reply) }
            // The first field of hiredis redisReply is type. All three commands return a status on success.
            guard reply.load(as: Int32.self) == 5 else { throw failed }
        }
        try status(target.account == "default" ? ["AUTH", password] : ["AUTH", target.account, password])
        try status(["SELECT", target.resource])
        try status(["PING"])
    }
}

// Keep each handle loaded for the lifetime of the desktop process.
private final class ClientLibrary: @unchecked Sendable {
    private let handle: UnsafeMutableRawPointer
    private let unavailable: DatabaseReadError

    static let mysql = Result {
        try ClientLibrary(paths: ["mysql-client", "mysql-client@8.4", "mysql"].map { "opt/\($0)/lib/libmysqlclient.dylib" },
                          code: "mysql_driver_unavailable")
    }
    static let redis = Result {
        try ClientLibrary(paths: ["opt/hiredis/lib/libhiredis.1.dylib"], code: "redis_driver_unavailable")
    }

    private init(paths: [String], code: String) throws {
        let locations = ["/opt/homebrew/", "/usr/local/"].flatMap { root in paths.map { root + $0 } }
        guard let handle = locations.lazy.compactMap({ dlopen($0, RTLD_NOW | RTLD_LOCAL) }).first else {
            throw DatabaseReadError(code)
        }
        self.handle = handle
        unavailable = DatabaseReadError(code)
    }

    func symbol<T>(_ name: String, _ type: T.Type) throws -> T {
        guard let address = dlsym(handle, name) else { throw unavailable }
        return unsafeBitCast(address, to: type)
    }
}
