import Darwin
import Foundation
import Security

/// Keep the host's stdio pipes (and PID) when an installed Komo is replaced.
/// The MCP server has no per-session state, and each call opens its own IPC connection.
struct MCPUpgrade {
    private let app: URL
    private let executable: URL
    private let original: stat

    init?(bundle: Bundle = .main) {
        guard bundle.bundleIdentifier == "com.kelvin.kmonitor",
              let url = bundle.executableURL?.resolvingSymlinksInPath(),
              url == bundle.bundleURL.resolvingSymlinksInPath().appending(path: "Contents/MacOS/Komo")
        else { return nil }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        app = bundle.bundleURL.resolvingSymlinksInPath()
        executable = url
        original = info
    }

    /// Called before consuming a line. A successful exec never returns.
    func ready() -> Bool {
        var current = stat()
        guard lstat(executable.path, &current) == 0,
              current.st_mode & S_IFMT == S_IFREG else { return false }
        if current.st_dev == original.st_dev && current.st_ino == original.st_ino { return true }

        // Do not follow a redirected install path or run a partially copied bundle.
        guard executable.resolvingSymlinksInPath() == executable,
              Self.validReplacement(app) else { return false }
        execv(executable.path, CommandLine.unsafeArgv)
        return false
    }

    private static func validReplacement(_ app: URL) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        // Read the replacement's plist directly. Bundle.main describes the old process.
        guard let data = try? Data(contentsOf: app.appending(path: "Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleExecutable"] as? String == "Komo",
              let build = info["CFBundleVersion"] as? String, let version = Int(build), version >= 5,
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(#"identifier "com.kelvin.kmonitor""# as CFString,
                                             [], &requirement) == errSecSuccess, let requirement
        else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
    }

    /// Wait for input without reading ahead, so exec inherits even pipelined requests.
    static func waitForInput() -> Bool {
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        while poll(&descriptor, 1, -1) < 0 {
            if errno != EINTR { return false }
        }
        return descriptor.revents & Int16(POLLIN) != 0
    }
}
