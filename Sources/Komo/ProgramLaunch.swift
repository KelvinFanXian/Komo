import AppKit
import CryptoKit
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
                  "kind", "config", "envPrefix", "accountKey", "passwordEnv", "urlKey", "hostKey", "portKey",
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
        let variables = sources.compactMap(\.passwordVariable)
        var isDirectory: ObjCBool = false
        guard directory.hasPrefix("/"), clean(directory),
              FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue,
              (1...16).contains(sources.count),
              Set(variables).count == variables.count,
              sources.allSatisfy({ source in
                  if source.envPrefix != nil { return source.isValidRegistrationRequest }
                  guard let config = source.config, clean(config) else { return false }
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

    // Keep the first failure as decision, but guide the caller even when a later source needs a grant.
    static func preflightGuidance(_ checks: [Self]) -> [String: Any] {
        let grants = checks.indices.filter { checks[$0] == .grant }
        let other = checks.indices.filter { checks[$0].blocksLaunch && checks[$0] != .grant }
        var action = "预检未通过，禁止启动、改换口令或切换通道。按原请求的 sourceIndex（从 0 开始）一次说明全部问题。"
        if !grants.isEmpty {
            action += "仅对 grantReviewIndexes 中的源，说明固定项目名称、用途、已知代号或源角色、读写范围和账号实际权限风险。已有程序授权先核对，不重复授权。直接授权不能替代程序授权。"
            action += Self.grant.nextAction
        }
        if !other.isEmpty {
            action += "对 otherBlockingIndexes 中的源逐项按 nextAction 处理，不要求新增许可。"
        }
        action += "用户确认处理后按原请求重新 program_check 全部数据源。"
        return ["grantReviewIndexes": grants, "otherBlockingIndexes": other, "nextAction": action]
    }

    var nextAction: String {
        switch self {
        case .ready: "无需补充许可"
        case .localRedis: "本机免密 Redis，无需程序授权"
        case .grant: "请用户在 Komo「连接许可」核对该连接的程序授权口令和有效期。确实缺少时点矩形播放图标创建「程序授权」，点「保存授权」。"
        case .paused: "请用户核对暂停状态"
        case .disabled: "请用户核对程序能力开关"
        case .credential: "请用户在 Komo 核对独立凭据"
        case .config: "核对配置路径、字段、环境或登记目标。不要索取连接值、让用户重复填写或改换模式重试"
        case .missing: "请用户核对目标与连接登记"
        case .ambiguous: "仅使用已确认的连接代号消除歧义"
        case .invalid: "核对请求字段，不猜测口令"
        }
    }
}

struct ProgramLaunch {
    private enum Binding: Equatable, Encodable {
        case localRedis(ConnectionTarget)
        case managed(Managed)
    }

    private struct Managed: Equatable, Encodable {
        let variable: String
        let parameters: [String: String]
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
        let targets = request.sources.map { source in
            Result { source.envPrefix == nil ? try source.target(in: root) : nil }
        }
        let registry = request.sources.allSatisfy(\.requestsLocalRedis) ? nil : try? database.file.load()
        let now = Date()
        func bind(_ index: Int) throws -> Binding {
            let source = request.sources[index]
            let target = try targets[index].get()
            if source.requestsLocalRedis, let target { return .localRedis(target) }
            guard let registry else { throw DatabaseReadError("local_state_unavailable") }
            guard let variable = source.passwordVariable else { throw DatabaseReadError("invalid_request") }
            let matches = registry.connections.filter { record in
                if let target {
                    return (source.connection == nil || record.alias == source.connection) && record.target.matchesProgram(target)
                }
                return source.envPrefix != nil && record.alias == source.connection && record.target.kind == source.kind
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
            let parameters = try source.envPrefix.map { try record.target.programEnvironment(prefix: $0) } ?? [:]
            return .managed(Managed(variable: variable, parameters: parameters, id: record.id, revision: record.targetRevision,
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
        return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
    }

    private struct LaunchIdentity: Encodable {
        let request: ProgramRequest
        let bindings: [Binding]
        let root: String
        let files: [String: String]
    }

    private func fingerprint(_ request: ProgramRequest, _ bindings: [Binding], _ root: URL) throws -> Data {
        guard let command = request.command else { throw DatabaseReadError("invalid_request") }
        var files = [command[0]: try executableID(command[0])]
        // Include the entry script or JAR, not just its interpreter. Never read argument file contents.
        for argument in command.dropFirst() where !argument.hasPrefix("-") {
            let path = URL(fileURLWithPath: argument, relativeTo: root).standardizedFileURL.path
            if let identity = try? executableID(path) { files[path] = identity }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let input = LaunchIdentity(request: request, bindings: bindings, root: root.path, files: files)
        return Data(SHA256.hash(data: try encoder.encode(input)))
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
        let identity = try fingerprint(request, bindings, root)
        let grantIDs = Set(bindings.compactMap { binding -> UUID? in
            if case .managed(let item) = binding { return item.grant }
            return nil
        })
        func remembered() throws -> Bool {
            guard let current = try? database.file.load() else { throw DatabaseReadError("local_state_unavailable") }
            let approved = current.grants.filter { $0.confirmedPrograms?.contains(identity) == true }
            return !grantIDs.isEmpty && grantIDs.isSubset(of: approved.map(\.id))
        }
        let alreadyConfirmed = try remembered()
        let mappings = zip(request.sources, bindings).map { source, binding in
            switch binding {
            case .localRedis(let target):
                return "本机免密 Redis · \(target.address) · \(target.resource)\n\(source.config ?? "") · 不注入密码"
            case .managed(let item):
                let target = item.target
                let origin = source.config ?? "Komo 登记 · 注入连接资料和密码"
                let names = (item.parameters.keys.sorted() + [item.variable]).joined(separator: ", ")
                return "\(item.alias) · \(target.kind.label) · \(target.address) · \(target.resource) · \(target.account)\n\(origin) → \(names)"
            }
        }
        let review = Review(command: command, directory: root.path, mappings: mappings)
        guard alreadyConfirmed || confirm(review) else { throw DatabaseReadError("launch_not_confirmed") }
        func revalidate() throws {
            guard try request.validate() == root, try fingerprint(request, bindings, root) == identity,
                  try resolve(request, root: root) == bindings,
                  try !alreadyConfirmed || remembered() else {
                throw DatabaseReadError("target_changed")
            }
        }
        try revalidate()
        var secrets = [String: String]()
        for case .managed(let binding) in bindings {
            guard let value = try? database.readCredential(binding.credential),
                  !value.isEmpty, !value.utf8.contains(0) else { throw DatabaseReadError("credential_unavailable") }
            for (key, parameter) in binding.parameters { secrets[key] = parameter }
            secrets[binding.variable] = value
        }
        try revalidate()
        if !alreadyConfirmed {
            do { try database.file.rememberProgram(identity, grants: grantIDs) }
            catch { throw DatabaseReadError("local_state_unavailable") }
            try revalidate()
            guard try remembered() else { throw DatabaseReadError("target_changed") }
        }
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
        alert.messageText = "允许此程序使用所列连接并记住确认？"
        alert.informativeText = "后续相同启动跨会话免确认，每次仍核验程序授权。程序及子进程可读取注入的资料，实际权限由数据库账号决定。可在程序授权中重置确认。24 秒内未确认将取消。"
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        alert.addButton(withTitle: "确认并启动").keyEquivalent = ""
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
