import Darwin
import Foundation

/// Trust the selected directory, not a parent, a symlink target or a list of file hashes.
/// The runtime is still pinned. Arguments follow a script entry, never a shell.
enum ProjectScope {
    enum Access: String, Codable, Sendable { case readOnly, readWrite }

    static func identity(command: [String], root: URL) throws -> String? {
        guard command.count >= 2 else { return nil }
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        let runtime = URL(fileURLWithPath: command[0]).lastPathComponent
        var index = 1
        var profile = ""
        let extensions: Set<String>
        switch runtime {
        case "java":
            // Only a direct JAR with a small, non-executable option set earns directory trust.
            // Other JVM invocations retain exact-command confirmation.
            guard let jar = command.firstIndex(of: "-jar"), jar + 1 < command.count else { return nil }
            for flag in command[1..<jar] {
                if flag.wholeMatch(of: /-Dspring\.profiles\.active=[A-Za-z0-9_-]+/) != nil {
                    guard profile.isEmpty else { return nil }
                    profile = flag
                } else if flag.wholeMatch(of: /-X(m[sx]|ss)[1-9][0-9]*[kKmMgG]/) == nil,
                          !["-Dfile.encoding=UTF-8", "-Dflowable.eventregistry.enabled=false",
                            "-Dflowable.database-schema-update=false"].contains(flag) { return nil }
            }
            index = jar + 1
            guard !command[index].hasPrefix("@") else { throw DatabaseReadError("invalid_project_scope") }
            extensions = ["jar"]
            var options = Set<String>()
            for arg in command.dropFirst(index + 1) {
                guard let key = arg.split(separator: "=").first, options.insert(String(key)).inserted else { return nil }
                if ["--server.address=127.0.0.1", "--server.address=::1",
                    "--flowable.eventregistry.enabled=false", "--flowable.database-schema-update=false"].contains(arg) {
                    continue
                }
                if arg.hasPrefix("--logging.file.path=") {
                    let path = String(arg.dropFirst("--logging.file.path=".count))
                    _ = try contained(path, in: root)
                    continue
                }
                if arg.wholeMatch(of: /--spring\.profiles\.active=[A-Za-z0-9_-]+/) != nil {
                    guard profile.isEmpty else { return nil }
                    profile = arg
                } else if arg.hasPrefix("--server.port="),
                          let value = UInt16(arg.dropFirst("--server.port=".count)) {
                    guard arg == "--server.port=\(value)" else { return nil }
                } else { return nil }
            }
        case "node", "nodejs": extensions = ["js", "mjs", "cjs", "ts"]
        case "ruby": extensions = ["rb"]
        default:
            guard runtime.wholeMatch(of: /python(3(\.[0-9]+)?)?/) != nil else { return nil }
            extensions = ["py"]
        }
        if extensions == ["py"] {
            while index < command.count, ["-u", "-B", "-I", "-s", "-E"].contains(command[index]) { index += 1 }
        }
        guard index < command.count else { return nil }
        let entry = command[index]
        guard !entry.hasPrefix("-"), extensions.contains((entry as NSString).pathExtension) else { return nil }
        let invalid = DatabaseReadError("invalid_project_scope")
        let script = try contained(entry, in: root)
        var directory = stat(), file = stat()
        guard root.path != FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path,
              !["/Users", "/private/tmp", "/private/var", "/tmp", "/var", "/Applications"].contains(root.path),
              lstat(root.path, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR,
              lstat(script.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG else { throw invalid }
        try validateArguments(Array(command.dropFirst(index + 1)), root: root)
        let options = command[1..<index].joined(separator: ",")
        let policy = runtime == "java" ? "java-entry-v1" : options
        return policy + ":directory-v1:\(directory.st_dev):\(directory.st_ino):\(directory.st_birthtimespec.tv_sec):\(directory.st_birthtimespec.tv_nsec)"
    }

    private static func contained(_ path: String, in root: URL) throws -> URL {
        let invalid = DatabaseReadError("invalid_project_scope")
        guard !path.split(separator: "/").contains(".."), !path.hasPrefix("~") else { throw invalid }
        let url = URL(fileURLWithPath: path, relativeTo: root).standardizedFileURL
        guard url.path.hasPrefix(root.path + "/"), url.resolvingSymlinksInPath().path == url.path else { throw invalid }
        return url
    }

    private static func validateArguments(_ args: [String], root: URL) throws {
        let invalid = DatabaseReadError("invalid_project_scope")
        var i = 0
        while i < args.count {
            let parts = args[i].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let option = String(parts[0]).lowercased()
            guard !["-c", "-e", "-m", "-lc", "--eval", "--exec", "--execute", "--shell", "--command", "--code", "--require", "--import"].contains(option),
                  args[i].wholeMatch(of: /[\p{L}\p{N}_.:,=+\/-]+/) != nil else { throw invalid }
            let value = parts.count == 2 ? String(parts[1]) : args[i]
            if value.contains("/") || value == ".." { _ = try contained(value, in: root) }
            let digest = option.hasPrefix("--") && option.hasSuffix("sha256")
            if ["--batch", "--batch-id", "--batch-no", "--batch-name"].contains(option) || digest {
                if parts.count == 1 { i += 1 }
                guard i < args.count else { throw invalid }
                let typed = parts.count == 2 ? value : args[i]
                if digest {
                    guard typed.wholeMatch(of: /[0-9a-fA-F]{64}/) != nil else { throw invalid }
                } else {
                    guard typed.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_-]{0,95}/) != nil else { throw invalid }
                }
            }
            i += 1
        }
    }
}
