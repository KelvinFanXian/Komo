import Darwin
import Foundation

/// An explicit additional location never grants access to a directory of arbitrary files.
enum SpringLocation {
    static let flag = "--spring.config.additional-location="
    static let invalid = DatabaseReadError("invalid_spring_location")
    private static let extensions = ["yaml", "yml", "properties"]

    // Convert plain paths to explicit file resources so Spring and Komo use the same base.
    static func paths(_ argument: String, root: URL) throws -> [String] {
        let pieces = argument.dropFirst(flag.count).split(separator: ",", omittingEmptySubsequences: false)
        guard (1...8).contains(pieces.count) else { throw invalid }
        let paths = try pieces.map { piece -> String in
            var path = String(piece)
            if path.hasPrefix("optional:") { path.removeFirst("optional:".count) }
            if path.hasPrefix("file:") { path.removeFirst(5) }
            if path.hasPrefix("///") { path.removeFirst(2) }
            guard !path.hasPrefix("//"), !path.hasPrefix("~"),
                  path.wholeMatch(of: /[\p{L}\p{M}\p{N}_.\/ -]+/) != nil,
                  !path.split(separator: "/").contains(".."),
                  extensions.contains((path as NSString).pathExtension) else { throw invalid }
            let url = URL(fileURLWithPath: path, relativeTo: root).standardizedFileURL
            guard url.path.hasPrefix(root.path + "/"), !url.hasDirectoryPath,
                  url.path.wholeMatch(of: /[\p{L}\p{M}\p{N}_.\/ -]+/) != nil else { throw invalid }
            return String(url.path.dropFirst(root.path.count + 1))
        }
        guard Set(paths).count == paths.count else { throw invalid }
        return paths
    }

    static func normalized(_ command: [String], root: URL) throws -> [String] {
        guard let i = command.firstIndex(where: { $0.hasPrefix(flag) }) else { return command }
        var result = command
        let files = try paths(command[i], root: root)
        // Treat optional safety overrides as required. Missing files must not enable fallback.
        result[i] = flag + files.map { "file:" + root.appending(path: $0).path }.joined(separator: ",")
        return result
    }

    // Check only the file boundary. The trusted application owns configuration semantics.
    static func fingerprints(command: [String], root: URL) throws -> [String: String] {
        guard let argument = command.first(where: { $0.hasPrefix(flag) }) else { return [:] }
        var files = [String: String]()
        for path in try paths(argument, root: root) {
            let url = root.appending(path: path)
            var info = stat()
            guard url.resolvingSymlinksInPath().path == url.path,
                  lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1 else { throw invalid }
            files[path] = "\(info.st_dev):\(info.st_ino):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
        }
        return files
    }
}
