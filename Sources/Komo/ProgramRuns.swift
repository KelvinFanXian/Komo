import CryptoKit
import Darwin
import Foundation

enum ProgramQuery: Codable, Sendable {
    case status(UUID), lookup(String), history(Int), cancel(UUID)

    init(tool: String, arguments: [String: Any]) throws {
        let invalid = DatabaseReadError("invalid_request")
        if tool == "program_history" {
            guard Set(arguments.keys).isSubset(of: ["limit"]),
                  let count = (arguments["limit"] ?? 20) as? Int, (1...100).contains(count),
                  (arguments["limit"] as? NSNumber).map({ CFGetTypeID($0) != CFBooleanGetTypeID() }) ?? true else { throw invalid }
            self = .history(count)
        } else if tool == "program_status", arguments.count == 1, let key = arguments["idempotencyKey"] as? String,
                  ProgramRequest.validKey(key) {
            self = .lookup(key)
        } else {
            guard arguments.count == 1, let raw = arguments["executionId"] as? String,
                  let id = UUID(uuidString: raw) else { throw invalid }
            switch tool {
            case "program_status": self = .status(id)
            case "program_cancel": self = .cancel(id)
            default: throw invalid
            }
        }
    }
}

/// Owned by one desktop service. No commands, arguments, targets, secrets or output in the journal.
final class ProgramRuns: @unchecked Sendable {
    static let shared = ProgramRuns(directory: PermitFile.local.directory.appending(path: "Executions"))
    enum State: String, Codable {
        case checking, waiting, running, cancelling, cancelled, failed, succeeded, unknown
        var active: Bool { [.checking, .waiting, .running, .cancelling].contains(self) }
    }

    private struct Record: Codable {
        let id: UUID
        let key: Data?
        let request: Data
        let created: Date
        var state: State = .checking
        var pid: Int32?
        var exitCode: Int32?
        var decision = "allowed"
        var issue: ProgramIssue?
        var failure: JavaFailure?
        var buildDigest: Data?
        var updated = Date()

        var output: [String: Any] {
            var result: [String: Any] = ["executionId": id.uuidString, "status": state.rawValue,
                "createdAt": created.ISO8601Format(), "updatedAt": updated.ISO8601Format(), "result": decision]
            if let issue { result["reason"] = issue.rawValue }
            if let failure { result["startupFailure"] = failure.rawValue }
            if let pid { result["pid"] = pid }
            if let exitCode { result["exitCode"] = exitCode }
            return result
        }
    }

    private let directory: URL
    private let lock = NSLock()
    private var loaded = false
    private var records = [Record]()
    private var processes = [UUID: Process]()
    // Only in memory while the exact child is alive. Never capture its environment.
    private var recipes = [UUID: ProgramRequest]()

    func recipe(for pid: Int32) -> ProgramRequest? {
        lock.withLock {
            guard let child = processes.first(where: { $0.value.processIdentifier == pid && $0.value.isRunning })
            else { return nil }
            return recipes[child.key]
        }
    }

    // A previous desktop may have started this process. Its journal has no
    // connection mapping, so require a managed recipe rather than guessing.
    func previouslyManaged(_ pid: Int32) throws -> Bool {
        try lock.withLock {
            try load()
            return records.contains { $0.pid == pid && ($0.state == .unknown || $0.state.active) }
        }
    }

    private var ports = [UUID: UInt16]()
    private let unavailable = DatabaseReadError("local_state_unavailable")

    init(directory: URL) { self.directory = directory }
    private var url: URL { directory.appending(path: "runs.json") }

    private func load() throws {
        if loaded { return }
        var info = stat()
        let parent = directory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard lstat(parent.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
              mkdir(directory.path, 0o700) == 0 || errno == EEXIST,
              lstat(directory.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700 else { throw unavailable }
        if lstat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_mode & 0o777 == 0o600, info.st_size <= 32_000_000,
                  let stored = try? JSONDecoder().decode([Record].self, from: Data(contentsOf: url)) else { throw unavailable }
            records = stored
            // A PID from an earlier instance is neither proof of success nor safe to signal.
            for i in records.indices where records[i].state.active {
                records[i].state = .unknown
                records[i].decision = "execution_unknown"
            }
        } else if errno != ENOENT { throw unavailable }
        loaded = true
    }

    private func save() throws {
        let temp = directory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let data = try JSONEncoder().encode(records)
        guard data.count <= 32_000_000,
              FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(temp.path, url.path) == 0 else { throw unavailable }
    }

    private func change(_ id: UUID, _ update: (inout Record) -> Void) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        update(&records[i])
        records[i].updated = Date()
        // The reservation is already durable. If a later save fails, restart yields unknown, never a replay.
        try? save()
    }

    private static func hash(_ key: String) -> Data { Data(SHA256.hash(data: Data(key.utf8))) }

    func query(_ query: ProgramQuery) throws -> [String: Any] {
        try lock.withLock {
            try load()
            let record: Record?
            switch query {
            case .history(let count):
                guard (1...100).contains(count) else { throw DatabaseReadError("invalid_request") }
                return ["decision": "allowed", "executions": records.suffix(count).reversed().map(\.output)]
            case .status(let id): record = records.first { $0.id == id }
            case .lookup(let key):
                let hash = Self.hash(key)
                record = records.first { $0.key == hash }
            case .cancel(let id):
                if let row = records.first(where: { $0.id == id }) {
                    if row.state == .running, let child = processes[id], child.isRunning {
                        change(id) { $0.state = .cancelling }
                        child.terminate()
                    } else if row.state == .waiting || row.state == .checking {
                        change(id) { $0.state = .cancelled; $0.decision = "launch_cancelled" }
                    }
                }
                record = records.first { $0.id == id }
            }
            guard let record else { throw DatabaseReadError("execution_not_found") }
            var output = record.output
            if let port = ports[record.id], let child = processes[record.id], child.isRunning {
                let pid = child.processIdentifier
                let evidence = CommandOutput.read("/usr/sbin/lsof", ["-nP", "-a", "-p", String(pid),
                    "-iTCP:\(port)", "-sTCP:LISTEN", "-Fp"])
                let listening = evidence?.split(separator: "\n").contains("p\(pid)") == true
                output["listener"] = listening && child.isRunning ? "listening" : "unconfirmed"
            }
            output["decision"] = "allowed"
            return output
        }
    }

    func run(_ request: ProgramRequest, launch: ProgramLaunch = ProgramLaunch()) throws -> [String: Any] {
        guard request.command != nil, request.sources.contains(where: { $0.kind != .redis }) else {
            return try launch.perform(request)
        }
        guard request.idempotencyKey.map(ProgramRequest.validKey) ?? true else { throw DatabaseReadError("invalid_request") }
        var payload = request
        payload.sessionID = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let hash = Data(SHA256.hash(data: try encoder.encode(payload.managedRequest())))
        let legacyHash = Data(SHA256.hash(data: try encoder.encode(payload)))
        let id = UUID()
        let key = request.idempotencyKey.map(Self.hash)
        let previous: Record? = try lock.withLock {
            try load()
            if let key, let old = records.first(where: { $0.key == key }) {
                guard old.request == hash || old.request == legacyHash else { throw DatabaseReadError("idempotency_conflict") }
                return old
            }
            // Prune only unkeyed completed history. Never evict a deduplication key to make room.
            if records.count >= 1000, let index = records.firstIndex(where: { !$0.state.active && $0.key == nil }) {
                records.remove(at: index)
            }
            records.append(Record(id: id, key: key, request: hash, created: .now))
            do { try save() } catch { records.removeLast(); throw unavailable }
            return nil
        }
        if let previous {
            return previous.output.merging(["decision": previous.decision, "replayed": true]) { _, new in new }
        }
        do {
            let monitored = ProgramLaunch(database: launch.database, choose: { review in
                guard self.transition(id, to: .waiting) else { return nil }
                var pending = review
                pending.cancelled = {
                    self.lock.withLock { self.records.first(where: { $0.id == id })?.state == .cancelled }
                }
                let choice = launch.choose(pending)
                return self.transition(id, to: .checking) ? choice : nil
            })
            _ = try monitored.perform(request) { review, secrets in
                let child = ProgramLaunch.prepare(review, secrets: secrets)
                let diagnostics = review.buildDigest == nil ? nil : JavaDiagnostics(child)
                child.terminationHandler = { [weak self] process in
                    let failure = diagnostics?.finish()
                    self?.finished(id, code: process.terminationStatus, exited: process.terminationReason == .exit,
                                   failure: failure)
                }
                return try self.lock.withLock {
                    guard self.records.first(where: { $0.id == id })?.state == .checking else {
                        throw DatabaseReadError("launch_cancelled")
                    }
                    try child.run()
                    diagnostics?.drain()
                    self.processes[id] = child
                    var recipe = payload
                    recipe.idempotencyKey = nil
                    self.recipes[id] = try? recipe.managedRequest()
                    if let port = review.port, port > 0 { self.ports[id] = port }
                    self.change(id) {
                        $0.pid = child.processIdentifier
                        $0.state = .running
                        $0.buildDigest = review.buildDigest
                    }
                    return child.processIdentifier
                }
            }
        } catch {
            lock.withLock {
                change(id) {
                    if $0.state == .cancelled { return }
                    $0.state = .failed
                    $0.decision = (error as? DatabaseReadError)?.code ?? "launch_failed"
                    $0.issue = (error as? DatabaseReadError)?.issues.first ?? nil
                }
            }
        }
        return lock.withLock {
            guard let entry = records.first(where: { $0.id == id }) else { return ["decision": "execution_unknown"] }
            return entry.output.merging(["decision": entry.decision]) { _, new in new }
        }
    }

    private func transition(_ id: UUID, to state: State) -> Bool {
        lock.withLock {
            guard records.first(where: { $0.id == id })?.state.active == true else { return false }
            change(id) { $0.state = state }
            return true
        }
    }

    private func finished(_ id: UUID, code: Int32, exited: Bool, failure: JavaFailure?) {
        lock.withLock {
            ports[id] = nil
            processes[id] = nil
            recipes[id] = nil
            change(id) {
                $0.exitCode = code
                if code != 0 && $0.state != .cancelling { $0.failure = failure }
                $0.state = $0.state == .cancelling && !exited ? .cancelled : (exited && code == 0 ? .succeeded : .failed)
            }
        }
    }
}
