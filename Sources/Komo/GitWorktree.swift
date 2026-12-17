import Darwin
import Foundation

/// Service discovery only needs the nearest checkout and its own HEAD.
struct GitWorktree: Equatable {
    let root: String
    let branch: String

    static func find(from directory: String) -> GitWorktree? {
        guard directory.hasPrefix("/") else { return nil }
        var root = URL(fileURLWithPath: directory, isDirectory: true).resolvingSymlinksInPath()
        while root.path != "/" {
            let marker = root.appendingPathComponent(".git", isDirectory: false)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: marker.path, isDirectory: &isDirectory) {
                // Never attribute a nested checkout to its parent if the marker is broken.
                let metadata: URL
                if isDirectory.boolValue {
                    metadata = marker
                } else {
                    guard let line = readLine(marker), line.hasPrefix("gitdir: ") else { return nil }
                    let path = String(line.dropFirst("gitdir: ".count))
                    guard !path.isEmpty else { return nil }
                    metadata = URL(fileURLWithPath: path, isDirectory: true, relativeTo: root)
                }
                // Linked worktrees have their own HEAD, distinct from the common gitdir.
                guard let head = readLine(metadata.appendingPathComponent("HEAD", isDirectory: false)) else {
                    return nil
                }
                let prefix = "ref: refs/heads/"
                let branch = head.hasPrefix(prefix) ? String(head.dropFirst(prefix.count)) : ""
                return GitWorktree(root: root.path, branch: branch)
            }
            root.deleteLastPathComponent()
        }
        return nil
    }

    // A checkout can contain unexpected file types. Never block a scan on a FIFO
    // or load an unbounded file in place of a gitdir pointer or HEAD.
    private static func readLine(_ url: URL) -> String? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        let limit = 8192
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let data = try? file.read(upToCount: limit + 1), data.count <= limit,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let line = text.trimmingCharacters(in: .newlines)
        guard !line.isEmpty, line.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return line
    }
}
