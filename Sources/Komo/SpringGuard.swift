import Darwin
import Foundation

/// Conservative shape check for standard Spring Boot configuration. Never resolve a
/// file credential. Custom DataSource factories still require a project-side check.
enum SpringGuard {
    static func validate(archive: URL, root: URL, command: [String], sources: [ProgramSource]) throws {
        let invalid = DatabaseReadError("spring_config_unverified")
        let runtime = URL(fileURLWithPath: command[0]).resolvingSymlinksInPath()
        guard runtime.lastPathComponent == "java",
              runtime.deletingLastPathComponent().lastPathComponent == "bin",
              FileManager.default.fileExists(atPath: runtime.deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: "release").path) else {
            throw DatabaseReadError("invalid_project_scope")
        }
        let profile = command.first(where: { $0.hasPrefix("--spring.profiles.active=") ||
            $0.hasPrefix("-Dspring.profiles.active=") }).map { String($0.split(separator: "=")[1]) }
        let names = ["application", "application-" + (profile ?? "default")]
        let files = Set(names.flatMap { base in ["yml","yaml","properties"].map { base + "." + $0 } })
        let fm = FileManager.default
        // External files are mutable outside the approved archive. Never silently drop
        // them or override their non-database settings.
        func listing(_ url: URL) throws -> [String] {
            guard url.resolvingSymlinksInPath().path == url.path,
                  let paths = try? fm.contentsOfDirectory(atPath: url.path),
                  files.isDisjoint(with: paths) else { throw invalid }
            return paths
        }
        if try listing(root).contains("config") {
            let config = root.appending(path: "config")
            for path in try listing(config) {
                var directory: ObjCBool = false
                let child = config.appending(path: path)
                if fm.fileExists(atPath: child.path, isDirectory: &directory), directory.boolValue {
                    _ = try listing(child)
                }
            }
        }
        let entries = try unzip(["-Z1", archive.path], limit: 8_388_608).split(separator: "\n").map(String.init)
        guard entries.contains(where: { $0.hasPrefix("BOOT-INF/lib/jackson-databind-") && $0.hasSuffix(".jar") })
        else { throw invalid }
        let allowed = Set(["", "config/", "BOOT-INF/classes/", "BOOT-INF/classes/config/"].flatMap { prefix in
            files.map { prefix + $0 }
        })
        let active = entries.filter { allowed.contains($0) }
        guard Set(active).count == active.count else { throw invalid }
        for entry in active {
            try inspect(unzip(["-p", archive.path, entry], limit: 1_048_576),
                        yaml: !entry.hasSuffix(".properties"), profileSelected: profile != nil,
                        bindings: sources.compactMap(\.springBoot))
        }
        if let option = command.first(where: { $0.hasPrefix("--server.port=") }),
           let port = UInt16(option.dropFirst("--server.port=".count)), port > 0 {
            try checkPort(port, ipv6: command.contains("--server.address=::1"))
        }
    }

    // No shell, archive extraction, inherited unzip flags or captured diagnostic text.
    private static func unzip(_ arguments: [String], limit: Int) throws -> String {
        let invalid = DatabaseReadError("spring_config_unverified")
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        process.environment = ["LANG": "C"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
            defer {
                try? pipe.fileHandleForReading.close()
                if process.isRunning { process.waitUntilExit() }
            }
            var data = Data()
            while let block = try pipe.fileHandleForReading.read(upToCount: 65536), !block.isEmpty {
                guard data.count + block.count <= limit else { process.terminate(); throw invalid }
                data.append(block)
            }
            process.waitUntilExit()
            guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { throw invalid }
            return text
        } catch { throw invalid }
    }

    static func inspect(_ text: String, yaml: Bool, profileSelected: Bool, bindings: [SpringBinding]) throws {
        let invalid = DatabaseReadError("spring_config_unverified")
        let names = Set(bindings.compactMap(\.name))
        var stack: [(Int, String)] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || (!yaml && line.hasPrefix("!")) { continue }
            if yaml && (line == "---" || line.hasPrefix("--- #")) { stack.removeAll(); continue }
            let depth = raw.prefix(while: { $0 == " " }).count
            while let last = stack.last, last.0 >= depth { stack.removeLast() }
            if yaml && line.hasPrefix("- ") {
                guard !stack.map({ $0.1 }).joined(separator: ".").contains("datasource") else { throw invalid }
                continue
            }
            guard !raw.hasPrefix("\t"), !line.hasPrefix("<<"),
                  let split = line.firstIndex(where: { $0 == ":" || (!yaml && $0 == "=") }) else { throw invalid }
            let key = line[..<split].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !key.contains("\\"), !key.contains("\""), !key.contains("'"),
                  !key.contains(where: \.isWhitespace) else { throw invalid }
            let value = line[line.index(after: split)...].drop(while: \.isWhitespace)
            let section = yaml && (value.isEmpty || value.hasPrefix("#"))
            let path = (stack.map { $0.1 } + [key]).joined(separator: ".")
            if section { stack.append((depth,key)) }
            let flat = path.lowercased().filter { $0 != "-" && $0 != "_" }
            guard !flat.hasPrefix("spring.config.import"), !flat.hasPrefix("spring.profiles.include"),
                  !flat.hasPrefix("spring.profiles.group"), !flat.hasPrefix("spring.application.json"),
                  !flat.hasPrefix("spring.config.location"), !flat.hasPrefix("spring.config.additionallocation"),
                  !flat.hasPrefix("spring.jndi"), !flat.hasPrefix("spring.flyway.url"),
                  !flat.hasPrefix("spring.liquibase.url"), !flat.hasPrefix("spring.r2dbc"),
                  profileSelected || flat != "spring.profiles.active" else { throw invalid }
            if yaml && (value.hasPrefix("{") || value.hasPrefix("&") || value.hasPrefix("*") ||
                         value.hasPrefix("!") || value.hasPrefix("|") || value.hasPrefix(">")) &&
                (flat == "spring" || flat.hasPrefix("spring.")) { throw invalid }
            if !yaml && line.hasSuffix("\\") { throw invalid }
            guard flat.hasPrefix("spring.datasource") else { continue }
            let parts = flat.split(separator: ".").map(String.init)
            guard parts.count >= 2, parts[1] == "datasource", !flat.contains("[") else { throw invalid }
            if parts.count == 2 { guard section else { throw invalid }; continue }
            if parts[2] == "dynamic" {
                guard !names.isEmpty else { throw invalid }
                if parts.count >= 4 && parts[3] == "datasource" {
                    if parts.count > 4 {
                        let original = path.split(separator: ".")
                        guard original.count > 4, names.contains(String(original[4])) else {
                            throw DatabaseReadError("undeclared_spring_source")
                        }
                    }
                    if parts.count <= 5 { guard section else { throw invalid }; continue }
                }
            }
            if ["url","username","password","driverclassname","jdbcurl","jndiname","datasourceclassname",
                "connectionproperties","datasourceproperties","druidproperties"].contains(parts.last!) {
                let base = names.isEmpty ? parts.count == 3 :
                    parts.count == 6 && parts[2] == "dynamic" && parts[3] == "datasource"
                guard base, ["url","username","password","driverclassname"].contains(parts.last!) else { throw invalid }
            }
        }
    }

    private static func checkPort(_ port: UInt16, ipv6: Bool) throws {
        let fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DatabaseReadError("port_check_failed") }
        defer { close(fd) }
        func check<T>(_ address: inout T) throws {
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<T>.size))
                }
            }
            guard result == 0 else { throw DatabaseReadError(errno == EADDRINUSE ? "port_in_use" : "port_check_failed") }
        }
        if ipv6 {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            address.sin6_addr = in6addr_loopback
            try check(&address)
        } else {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            try check(&address)
        }
    }
}
