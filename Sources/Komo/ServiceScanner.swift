import Darwin
import Foundation

enum CommandOutput {
    static func read(_ executable: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}

enum LsofParser {
    static func parse(_ output: String) -> [ListeningProcess] {
        struct Accumulator {
            var pid: Int32
            var command = ""
            var userID: UInt32 = 0
            var ports = Set<Int>()
            var addresses = Set<String>()
        }

        var result: [ListeningProcess] = []
        var current: Accumulator?

        func finish() {
            guard let value = current, !value.ports.isEmpty else { return }
            result.append(ListeningProcess(
                pid: value.pid,
                command: value.command,
                userID: value.userID,
                ports: value.ports.sorted(),
                addresses: value.addresses.sorted()
            ))
        }

        for rawLine in output.split(separator: "\n") {
            guard let tag = rawLine.first else { continue }
            let value = String(rawLine.dropFirst())
            switch tag {
            case "p":
                finish()
                current = Int32(value).map { Accumulator(pid: $0) }
            case "c": current?.command = value
            case "u": current?.userID = UInt32(value) ?? 0
            case "n":
                if let port = port(from: value) {
                    current?.ports.insert(port)
                    current?.addresses.insert(value)
                }
            default: break
            }
        }
        finish()
        return result
    }

    static func port(from address: String) -> Int? {
        guard let colon = address.lastIndex(of: ":"),
              let port = Int(address[address.index(after: colon)...]),
              (1...65535).contains(port) else { return nil }
        return port
    }
}

enum JavaProcessParser {
    static func processIDs(_ output: String, userID: UInt32) -> [Int32] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3,
                  let pid = Int32(fields[0]),
                  UInt32(fields[1]) == userID,
                  ["java", "javaw"].contains(URL(fileURLWithPath: String(fields[2])).lastPathComponent.lowercased())
            else { return nil }
            return pid
        }
    }

    static func identity(_ output: String) -> JavaProcessIdentity? {
        // macOS ps 的 lstart 固定为 24 个字符；余下的是完整启动命令。
        guard output.count > 24 else { return nil }
        let startedAt = String(output.prefix(24)).trimmingCharacters(in: .whitespaces)
        let command = String(output.dropFirst(24)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !startedAt.isEmpty,
              let range = command.range(of: " -jar ") else { return nil }
        let value = command[range.upperBound...].trimmingCharacters(in: .whitespaces)
        let jarPath: String
        if let quote = value.first, quote == "\"" || quote == "'" {
            guard let end = value.dropFirst().firstIndex(of: quote) else { return nil }
            jarPath = String(value[value.index(after: value.startIndex)..<end])
        } else {
            jarPath = String(value.prefix(while: { !$0.isWhitespace }))
        }
        guard !jarPath.isEmpty else { return nil }
        return JavaProcessIdentity(startedAt: startedAt, launchCommand: command, jarPath: jarPath)
    }
}

enum ServiceScanner {
    static func scan(rootFilter: String?) throws -> [MonitoredService] {
        guard let output = CommandOutput.read("/usr/sbin/lsof", ["-nP", "-Fpcun", "-iTCP", "-sTCP:LISTEN"]) else {
            throw MonitorError.lsofFailed
        }
        let ownUserID = UInt32(geteuid())
        let filter = rootFilter.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        var services: [MonitoredService] = []
        let listeners = LsofParser.parse(output).filter { $0.userID == ownUserID }
        let listeningIDs = Set(listeners.map(\.pid))
        var javaIdentities: [Int32: JavaProcessIdentity] = [:]
        if let processList = CommandOutput.read("/bin/ps", ["-U", String(ownUserID), "-o", "pid=,uid=,comm=", "-ww"]) {
            for pid in JavaProcessParser.processIDs(processList, userID: ownUserID) {
                guard let details = CommandOutput.read("/bin/ps", ["-p", String(pid), "-o", "lstart=", "-o", "command=", "-ww"]),
                      let identity = JavaProcessParser.identity(details) else { continue }
                javaIdentities[pid] = identity
            }
        }

        for process in listeners {
            guard let worktree = gitWorktree(for: process.pid, java: javaIdentities[process.pid]),
                  ServiceScope.includes(worktree: worktree, selectedRoot: filter, home: home),
                  let branch = CommandOutput.read("/usr/bin/git", ["-C", worktree, "branch", "--show-current"])?
                    .trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
            services.append(MonitoredService(
                pid: process.pid,
                command: process.command,
                userID: process.userID,
                worktree: worktree,
                branch: branch,
                ports: process.ports,
                addresses: process.addresses,
                javaIdentity: javaIdentities[process.pid]
            ))
        }
        for (pid, identity) in javaIdentities where !listeningIDs.contains(pid) {
            guard let worktree = gitWorktree(for: pid, java: identity),
                  ServiceScope.includes(worktree: worktree, selectedRoot: filter, home: home),
                  let branch = CommandOutput.read("/usr/bin/git", ["-C", worktree, "branch", "--show-current"])?
                    .trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
            services.append(MonitoredService(
                pid: pid, command: "java", userID: ownUserID,
                worktree: worktree, branch: branch, ports: [], addresses: [],
                javaIdentity: identity
            ))
        }
        return services.sorted {
            if $0.group != $1.group {
                let order = $0.group.title.localizedStandardCompare($1.group.title)
                if order != .orderedSame { return order == .orderedAscending }
                return $0.group.sortKey < $1.group.sortKey
            }
            if $0.worktree != $1.worktree { return $0.worktree < $1.worktree }
            return $0.pid < $1.pid
        }
    }

    private static func gitWorktree(for pid: Int32, java: JavaProcessIdentity?) -> String? {
        guard let output = CommandOutput.read("/usr/sbin/lsof", ["-nP", "-a", "-p", String(pid), "-d", "cwd", "-Fpn"]),
              let cwd = output.split(separator: "\n").first(where: { $0.first == "n" }).map({ String($0.dropFirst()) })
        else { return nil }
        return worktree(cwd: cwd, jarPath: java?.jarPath) { directory in
            guard let root = CommandOutput.read("/usr/bin/git", ["-C", directory, "rev-parse", "--show-toplevel"])?
                .trimmingCharacters(in: .whitespacesAndNewlines), !root.isEmpty else { return nil }
            return URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        }
    }

    // A launcher can run from the common parent of several independent worktrees.
    static func worktree(cwd: String, jarPath: String?, gitRoot: (String) -> String?) -> String? {
        if let root = gitRoot(cwd) { return root }
        guard let jarPath, !jarPath.isEmpty else { return nil }
        let base = URL(fileURLWithPath: cwd, isDirectory: true)
        let jar = URL(fileURLWithPath: jarPath, relativeTo: base).absoluteURL.resolvingSymlinksInPath()
        guard (try? jar.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        let directory = jar.deletingLastPathComponent().path
        return directory == cwd ? nil : gitRoot(directory)
    }
}

enum ServiceScope {
    static func includes(worktree: String, selectedRoot: String?, home: String) -> Bool {
        if let selectedRoot {
            return worktree == selectedRoot || worktree.hasPrefix(selectedRoot + "/")
        }
        guard worktree.hasPrefix(home + "/") else { return false }
        let relative = worktree.dropFirst(home.count + 1)
        guard let first = relative.split(separator: "/").first else { return false }
        return first != "Library" && !first.hasPrefix(".")
    }
}
