import Darwin
import Foundation

enum FavoriteError: LocalizedError {
    case unavailable, unsafe, changed, busy, branch, authorization, failed

    var errorDescription: String? {
        switch self {
        case .unavailable: "无法还原启动参数。请从原项目启动，或通过 Komo 程序授权启动后收藏。"
        case .unsafe: "启动参数可能包含敏感信息或无法安全复用，未保存。请改用项目内固定入口。"
        case .changed: "目录、入口或启动文件已变化。请从项目重新启动后更新收藏。"
        case .busy: "已有进程运行或端口被占用，未重复启动。"
        case .branch: "该目录已切换分支。请切回收藏时的分支再启动。"
        case .authorization: "程序授权未通过，请在「连接许可」中核对连接和有效期。"
        case .failed: "启动未成功，请检查项目的启动文件和本机日志。"
        }
    }
}

/// A launch recipe never carries an inherited environment, an execution key or a previous approval.
struct ServiceFavorite: Codable, Identifiable, Sendable {
    let id: UUID
    let worktree: String
    let branch: String
    let command: String
    let ports: [Int]
    let jar: String?
    let request: ProgramRequest
    private let directoryID: String
    var name: String { URL(fileURLWithPath: worktree).lastPathComponent }
    var group: ServiceGroup { branch.isEmpty ? .directory(worktree) : .branch(branch) }
    var managed: Bool { !request.sources.isEmpty }

    init(service: MonitoredService, request: ProgramRequest) throws {
        self.id = UUID()
        worktree = service.worktree
        branch = service.branch
        command = service.command
        ports = service.ports
        jar = service.javaIdentity?.jarPath
        var copy = request
        copy.sessionID = nil
        copy.idempotencyKey = nil
        if !copy.sources.isEmpty { copy = try copy.managedRequest() }
        self.request = copy
        directoryID = try Self.identity(copy.directory)
        try validate()
    }

    func matches(_ service: MonitoredService) -> Bool {
        guard worktree == service.worktree, command == service.command, branch == service.branch else { return false }
        if let jar, let other = service.javaIdentity?.jarPath, jar != other { return false }
        if ports.isEmpty || service.ports.isEmpty { return jar != nil && jar == service.javaIdentity?.jarPath }
        return !Set(ports).isDisjoint(with: service.ports)
    }

    func matches(search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || ([worktree, group.title, command] + ports.map(String.init))
            .contains { $0.localizedCaseInsensitiveContains(query) }
    }

    private static func identity(_ path: String) throws -> String {
        var file = stat()
        guard path.hasPrefix("/"), lstat(path, &file) == 0, file.st_mode & S_IFMT == S_IFDIR else {
            throw FavoriteError.changed
        }
        return "\(file.st_dev):\(file.st_ino):\(file.st_birthtimespec.tv_sec):\(file.st_birthtimespec.tv_nsec)"
    }

    static func safe(_ args: [String]) -> Bool {
        guard let exe = args.first, exe.hasPrefix("/"), args.count <= 128,
              args.joined().utf8.count <= 8192 else { return false }
        return args.allSatisfy { arg in
            guard !arg.isEmpty, arg.rangeOfCharacter(from: .controlCharacters) == nil,
                  !arg.contains("://") || arg.hasPrefix(SpringLocation.flag) else { return false }
            let key = arg.lowercased().filter(\.isLetter)
            return !["password","passwd","passphrase","requirepass","masterauth","token","apikey",
                     "accesskey","secret","credential","authorization","privatekey","cookie","jdbcurl","datasourceusername","datasourceurl","bearer"]
                .contains(where: key.contains) &&
                !["-p","-a","--auth","--pass","--pwd","-c","-e","--eval","--exec"].contains(String(arg.prefix { $0 != "=" }))
        }
    }

    func validate() throws {
        guard try Self.identity(request.directory) == directoryID,
              let tree = GitWorktree.find(from: request.directory), tree.root == worktree else {
            throw FavoriteError.changed
        }
        guard tree.branch == branch else { throw FavoriteError.branch }
        guard let args = request.command, Self.safe(args) else { throw FavoriteError.unsafe }
        guard FileManager.default.isExecutableFile(atPath: args[0]) else { throw FavoriteError.changed }
        if managed {
            guard request.sources.allSatisfy({ $0.kind != .redis }) else { throw FavoriteError.authorization }
            _ = try request.validate()
        } else {
            let root = URL(fileURLWithPath: request.directory, isDirectory: true)
            if ServiceRuntime(command: command) == .redis {
                guard args.count == 2, URL(fileURLWithPath: args[0]).lastPathComponent == "redis-server",
                      args[1].hasSuffix(".conf"), !args[1].hasPrefix("-"),
                      let file = try? URL(fileURLWithPath: args[1], relativeTo: root).resolvingSymlinksInPath()
                        .resourceValues(forKeys: [.isRegularFileKey]), file.isRegularFile == true,
                      URL(fileURLWithPath: args[1], relativeTo: root).resolvingSymlinksInPath().path.hasPrefix(worktree + "/")
                else { throw FavoriteError.changed }
            } else {
                guard try ProjectScope.identity(command: args, root: root) != nil else { throw FavoriteError.unsafe }
                _ = try SpringLocation.fingerprints(command: args, root: root)
            }
        }
    }

    func launch(client: (ProgramRequest) throws -> [String: Any] = PermitServiceClient().program) throws -> Int32 {
        try validate()
        let active = try ServiceScanner.scan(rootFilter: worktree)
        guard !active.contains(where: { matches($0) }),
              let sockets = CommandOutput.read("/usr/sbin/lsof", ["-nP","-Fpcun","-iTCP","-sTCP:LISTEN"]),
              !LsofParser.parse(sockets).contains(where: { !Set(ports).isDisjoint(with: $0.ports) })
        else { throw FavoriteError.busy }
        try validate()
        if managed {
            var check = request
            check.command = nil
            check.access = nil
            guard try client(check)["decision"] as? String == "allowed" else { throw FavoriteError.authorization }
            try validate()
            var run = request
            run.idempotencyKey = UUID().uuidString
            let result = try client(run)
            guard result["decision"] as? String == "allowed", let value = result["pid"] as? Int, let pid = Int32(exactly: value), pid > 0 else {
                throw DatabaseReadError(result["decision"] as? String ?? "launch_failed")
            }
            return pid
        }
        guard let args = request.command else { throw FavoriteError.changed }
        let review = ProgramLaunch.Review(command: args, directory: request.directory, mappings: [])
        return try ProgramLaunch.start(review, secrets: [:])
    }
}

struct FavoriteDraft: Identifiable, Sendable {
    let service: MonitoredService
    let directory: String
    let arguments: [String]
    var requiresGrant = false
    var id: Int32 { service.pid }

    static func capture(_ service: MonitoredService) throws -> Self {
        guard service.userID == geteuid(),
              let cwd = CommandOutput.read("/usr/sbin/lsof", ["-nP","-a","-p",String(service.pid),"-d","cwd","-Fpn"])?
                .split(separator: "\n").first(where: { $0.first == "n" })?.dropFirst(),
              GitWorktree.find(from: String(cwd))?.root == service.worktree else { throw FavoriteError.changed }
        var mib = [CTL_KERN, KERN_PROCARGS2, service.pid]
        var size = Int(ARG_MAX)
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0 else { throw FavoriteError.unavailable }
        var args = try argumentsOnly(bytes.prefix(size), redis: service.runtime == .redis)
        if service.runtime == .node, args.count >= 2, !args[1].hasPrefix("-") {
            // Package managers commonly launch Vite via node_modules/.bin/vite.
            let entry = URL(fileURLWithPath: args[1], relativeTo: URL(fileURLWithPath: String(cwd), isDirectory: true))
                .resolvingSymlinksInPath()
            if entry.path.hasPrefix(service.worktree + "/") { args[1] = entry.path }
        }
        guard ServiceFavorite.safe(args) else { throw FavoriteError.unsafe }
        return Self(service: service, directory: String(cwd), arguments: args)
    }

    // Stop at argc. Do not decode environment strings or reconstruct argv from whitespace.
    static func argumentsOnly(_ bytes: ArraySlice<UInt8>, redis: Bool) throws -> [String] {
        guard bytes.count > 4 else { throw FavoriteError.unavailable }
        let count = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard (1...128).contains(count) else { throw FavoriteError.unavailable }
        var rest = bytes.dropFirst(4)
        func next() throws -> String {
            guard let end = rest.firstIndex(of: 0),
                  let value = String(bytes: rest[..<end], encoding: .utf8), !value.isEmpty else {
                throw FavoriteError.unavailable
            }
            rest = rest[(end + 1)...]
            return value
        }
        let executable = try next()
        // Redis can replace argv with its status. Never treat that title as a launch command.
        if redis { return [executable] }
        rest = rest.drop(while: { $0 == 0 })
        _ = try next()
        var args = [executable]
        for _ in 1..<count { args.append(try next()) }
        return args
    }
}
