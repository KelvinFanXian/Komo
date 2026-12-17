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
        let extensions: Set<String>
        switch runtime {
        case "node", "nodejs": extensions = ["js", "mjs", "cjs", "ts"]
        case "ruby": extensions = ["rb"]
        default:
            guard runtime.wholeMatch(of: /python(3(\.[0-9]+)?)?/) != nil else { return nil }
            extensions = ["py"]
        }
        var index = 1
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
        return command[1..<index].joined(separator: ",") + ":directory-v1:\(directory.st_dev):\(directory.st_ino):\(directory.st_birthtimespec.tv_sec):\(directory.st_birthtimespec.tv_nsec)"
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
