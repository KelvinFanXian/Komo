import AppKit
import Foundation
import Synchronization

struct ProgramRequest: Codable {
    let directory: String
    let sources: [ProgramSource]
    var purpose: String?
    var command: [String]?

    static func decode(_ data: Data, launch: Bool) throws -> Self {
        let invalid = DatabaseReadError("invalid_request")
        guard data.count <= 131_072,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: ["directory", "sources", "purpose", "command"]),
              let sources = object["sources"] as? [[String: String]],
              sources.allSatisfy({ Set($0.keys).isSubset(of: [
                  "kind", "config", "accountKey", "passwordEnv", "urlKey", "hostKey", "portKey",
                  "resourceKey", "connection", "purpose"
              ]) }),
              !object.keys.contains("purpose") || object["purpose"] is String,
              launch == object.keys.contains("command"),
              let request = try? JSONDecoder().decode(Self.self, from: data),
              launch == (request.command != nil) else { throw invalid }
        return request
    }

    func validate() throws -> URL {
        let invalid = DatabaseReadError("invalid_request")
        func clean(_ value: String) -> Bool {
            !value.isEmpty && value.unicodeScalars.allSatisfy {
                !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
            }
        }
        let variables = sources.compactMap(\.passwordEnv)
        var isDirectory: ObjCBool = false
        guard directory.hasPrefix("/"), clean(directory),
              FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue,
              (1...16).contains(sources.count),
              Set(variables).count == variables.count,
              sources.allSatisfy({ source in
                  guard clean(source.config) else { return false }
                  if source.requestsLocalRedis { return source.connection == nil && source.purpose == nil }
                  guard let variable = source.passwordEnv, source.accountKey != nil else { return false }
                  return variable.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]{0,127}/) != nil &&
                      ["PASSWORD", "PASS", "PWD", "SECRET"].contains(where: variable.uppercased().hasSuffix) &&
                      !["DYLD_", "LD_"].contains(where: variable.uppercased().hasPrefix) && variable != "PWD"
              }) else { throw invalid }
        if let command {
            guard let executable = command.first, executable.hasPrefix("/"), command.count <= 128,
                  command.allSatisfy(clean), command.joined().utf8.count <= 8192,
                  command.dropFirst().allSatisfy({ argument in
                      let key = argument.prefix { $0 != "=" }.lowercased()
                      return !["password", "passwd", "pwd", "secret", "token"].contains(where: key.hasSuffix)
                          && !argument.contains("://")
                  }),
                  FileManager.default.isExecutableFile(atPath: executable) else { throw invalid }
        }
        let root = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        guard root.path != "/" else { throw invalid }
        return root
    }
}

// Only fixed codes and actions may leave the desktop. The caller knows its own source order.
enum ProgramSourceCheck: String {
    case ready, paused
    case localRedis = "local_redis"
    case grant = "no_valid_grant"
    case disabled = "capability_disabled"
    case credential = "missing_credential"
    case config = "invalid_target_config"
    case missing = "target_not_found"
    case ambiguous = "ambiguous_target"
    case invalid = "invalid_request"

    var blocksLaunch: Bool { self != .ready && self != .localRedis }

    var nextAction: String {
        switch self {
        case .ready: "无需补充许可"
        case .localRedis: "本机免密 Redis，无需程序许可"
        case .grant: "请用户在 Komo 核对程序口令及期限，缺少时为该连接创建「程序」许可，配置后重新预检"
        case .paused: "请用户核对暂停状态"
        case .disabled: "请用户核对程序能力开关"
        case .credential: "请用户在 Komo 核对独立凭据"
        case .config: "核对项目配置路径、字段和实际启动环境"
        case .missing: "请用户核对目标与连接登记"
        case .ambiguous: "仅使用已确认的连接代号消除歧义"
        case .invalid: "核对请求字段，不猜测口令"
        }
    }
}

struct ProgramLaunch {
    private enum Binding: Equatable {
        case localRedis(ConnectionTarget)
        case managed(Managed)
    }

    private struct Managed: Equatable {
        let variable: String
        let id: UUID
        let revision: UUID
        let credential: UUID
        let alias: String
        let target: ConnectionTarget
        let grant: UUID
    }

    struct Review: Sendable {
        let command: [String]
        let directory: String
        let mappings: [String]
    }

    let database: DatabaseRead
    let confirm: (Review) -> Bool

    init(database: DatabaseRead = DatabaseRead(), confirm: @escaping (Review) -> Bool = ProgramConfirmation.ask) {
        self.database = database
        self.confirm = confirm
    }

    private func resolve(_ request: ProgramRequest, root: URL) throws -> [Binding] {
        // Read project files before taking the authorization snapshot, including on both launch rechecks.
        let targets = request.sources.map { source in Result { try source.target(in: root) } }
        let registry = request.sources.allSatisfy(\.requestsLocalRedis) ? nil : try? database.file.load()
        let now = Date()
        func bind(_ index: Int) throws -> Binding {
            let source = request.sources[index]
            let target = try targets[index].get()
            if source.requestsLocalRedis { return .localRedis(target) }
            guard let registry else { throw DatabaseReadError("local_state_unavailable") }
            guard let variable = source.passwordEnv else { throw DatabaseReadError("invalid_request") }
            let matches = registry.connections.filter {
                (source.connection == nil || $0.alias == source.connection) && $0.target.matchesProgram(target)
            }
            guard matches.count == 1, let record = matches.first else {
                throw DatabaseReadError(matches.isEmpty ? "target_not_found" : "ambiguous_target")
            }
            let purpose = source.purpose ?? request.purpose ?? PermitOperation.program.defaultPurpose
            let permit = PermitRequest(connection: record.alias, operation: .program, purpose: purpose)
            let decision = registry.decision(for: permit, at: now, credentialExists: database.credentialExists)
            guard decision == .allowed else { throw DatabaseReadError(decision.rawValue) }
            guard let id = record.credentialID, let grant = registry.grants.first(where: {
                $0.operation == .program && $0.purpose == purpose && !$0.isPaused && $0.isCurrent(for: record, at: now)
            }) else { throw DatabaseReadError("no_valid_grant") }
            return .managed(Managed(variable: variable, id: record.id, revision: record.targetRevision,
                                    credential: id, alias: record.alias, target: record.target, grant: grant.id))
        }

        // Only preflight collects all outcomes. A launch always fails at the first problem.
        guard request.command == nil else { return try request.sources.indices.map(bind) }
        var bindings = [Binding]()
        var checks = [ProgramSourceCheck]()
        for (index, source) in request.sources.enumerated() {
            do {
                bindings.append(try bind(index))
                checks.append(source.requestsLocalRedis ? .localRedis : .ready)
            } catch let error as DatabaseReadError {
                guard let check = ProgramSourceCheck(rawValue: error.code), check.blocksLaunch else { throw error }
                checks.append(check)
            }
        }
        if let first = checks.first(where: \.blocksLaunch) {
            throw DatabaseReadError(first.rawValue, checks: checks)
        }
        return bindings
    }

    private func executableID(_ path: String) throws -> String {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw DatabaseReadError("invalid_request")
        }
        return "\(info.st_dev):\(info.st_ino):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
    }

    func perform(_ request: ProgramRequest,
                 spawn: (Review, [String: String]) throws -> Int32 = ProgramLaunch.start) throws -> [String: Any] {
        let root = try request.validate()
        let bindings = try resolve(request, root: root)
        // With no credentials to deliver the caller uses its normal execution context.
        // Never turn the desktop service into an unconfirmed arbitrary process launcher.
        if request.sources.allSatisfy(\.requestsLocalRedis) {
            return ["decision": "allowed", "count": bindings.count, "launchLocally": true]
        }
        guard let command = request.command else { return ["decision": "allowed", "count": bindings.count] }
        let executable = try executableID(command[0])
        let mappings = zip(request.sources, bindings).map { source, binding in
            switch binding {
            case .localRedis(let target):
                return "本机免密 Redis · \(target.address) · \(target.resource)\n\(source.config) · 不注入密码"
            case .managed(let item):
                let target = item.target
                return "\(item.alias) · \(target.kind.label) · \(target.address) · \(target.resource) · \(target.account)\n\(source.config) → \(item.variable)"
            }
        }
        let review = Review(command: command, directory: root.path, mappings: mappings)
        guard confirm(review) else { throw DatabaseReadError("launch_not_confirmed") }
        func revalidate() throws {
            guard try request.validate() == root, try executableID(command[0]) == executable,
                  try resolve(request, root: root) == bindings else {
                throw DatabaseReadError("target_changed")
            }
        }
        try revalidate()
        var secrets = [String: String]()
        for case .managed(let binding) in bindings {
            guard let value = try? database.readCredential(binding.credential),
                  !value.isEmpty, !value.utf8.contains(0) else { throw DatabaseReadError("credential_unavailable") }
            secrets[binding.variable] = value
        }
        try revalidate()
        guard let pid = try? spawn(review, secrets), pid > 0 else { throw DatabaseReadError("launch_failed") }
        return ["decision": "allowed", "pid": pid]
    }

    static func start(_ review: Review, secrets: [String: String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: review.command[0])
        process.arguments = Array(review.command.dropFirst())
        process.currentDirectoryURL = URL(fileURLWithPath: review.directory, isDirectory: true)
        var env = ProcessInfo.processInfo.environment.filter { ["HOME", "LANG", "USER", "LOGNAME", "TMPDIR"].contains($0.key) }
        env["PATH"] = URL(fileURLWithPath: review.command[0]).deletingLastPathComponent().path
            + ":/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        process.environment = env.merging(secrets) { _, password in password }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process.processIdentifier
    }
}

enum ProgramConfirmation {
    private static let slot = DispatchSemaphore(value: 1)

    @MainActor
    static func makeAlert(_ review: ProgramLaunch.Review) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "允许本次程序启动并接收数据库密码？"
        alert.informativeText = "程序及子进程可读取密码。数据库账号决定实际权限，Komo 的读、写、DDL 开关不限制程序。只读请核对账号。暂停不终止已有进程。24 秒内未确认将取消。"
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        alert.addButton(withTitle: "允许本次启动").keyEquivalent = ""
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 204))
        scroll.hasVerticalScroller = true
        let details = NSTextView(frame: scroll.bounds)
        details.isEditable = false
        details.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        details.isVerticallyResizable = true
        details.textContainer?.widthTracksTextView = true
        details.string = "工作目录\n\(review.directory)\n\n程序与参数\n" +
            review.command.map { String(reflecting: $0) }.joined(separator: "\n") +
            "\n\n数据源与注入变量\n" + review.mappings.joined(separator: "\n\n")
        scroll.documentView = details
        alert.accessoryView = scroll
        return alert
    }

    // IPC work runs off the main thread. One request, one explicit local decision.
    static func ask(_ review: ProgramLaunch.Review) -> Bool {
        guard !Thread.isMainThread, slot.wait(timeout: .now()) == .success else { return false }
        let result = Mutex(false)
        let done = DispatchSemaphore(value: 0)
        let deadline = DispatchTime.now() + 24
        DispatchQueue.main.async {
            defer { slot.signal(); done.signal() }
            guard DispatchTime.now() < deadline, NSApp.modalWindow == nil else { return }
            let alert = makeAlert(review)
            let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
                MainActor.assumeIsolated {
                    if DispatchTime.now() >= deadline && NSApp.modalWindow === alert.window { NSApp.abortModal() }
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            NSApp.activate()
            let response = alert.runModal()
            if response == .alertSecondButtonReturn && DispatchTime.now() < deadline {
                result.withLock { $0 = true }
            }
        }
        guard done.wait(timeout: deadline) == .success else { return false }
        return result.withLock { $0 }
    }
}

enum ProgramCommand {
    static func run(arguments: ArraySlice<String>) -> Int32 {
        guard arguments.count == 1, let action = arguments.first, ["check", "run"].contains(action) else {
            FileHandle.standardError.write(Data("用法：Komo program check|run < 请求.json\n".utf8))
            return 64
        }
        do {
            let request = try ProgramRequest.decode(PermitCommand.readRequest(limit: 131_072), launch: action == "run")
            let result = try PermitServiceClient().program(request)
            let data = try JSONSerialization.data(withJSONObject: result, options: .sortedKeys)
            print(String(decoding: data, as: UTF8.self))
            return 0
        } catch {
            let failure = (error as? DatabaseReadError) ?? DatabaseReadError("invalid_request")
            let data = try? JSONSerialization.data(withJSONObject: failure.response)
            print(String(decoding: data ?? Data(), as: UTF8.self))
            return 1
        }
    }
}
