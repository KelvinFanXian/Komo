import Foundation

/// The client names configuration fields, never their values or a database password.
struct ProgramSource: Codable {
    let kind: ConnectionKind
    var config: String?
    var accountKey: String?
    var passwordEnv: String?
    var urlKey: String?
    var hostKey: String?
    var portKey: String?
    var resourceKey: String?
    var connection: String?
    var purpose: String?
    var envPrefix: String?

    var passwordVariable: String? { envPrefix.map { $0 + "_PASSWORD" } ?? passwordEnv }

    // A registered source has no file target. Never infer this mode from a missing or broken file.
    var isValidRegistrationRequest: Bool {
        guard let envPrefix, envPrefix.wholeMatch(of: /KOMO_[A-Z][A-Z0-9_]{0,47}/) != nil,
              let connection, !connection.isEmpty,
              connection.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        return [config, accountKey, passwordEnv, urlKey, hostKey, portKey, resourceKey].allSatisfy { $0 == nil }
    }

    // An omitted password variable requests a local, credential-free Redis source.
    // Never fall back to this path after a managed connection is denied.
    var requestsLocalRedis: Bool { kind == .redis && envPrefix == nil && passwordEnv == nil }

    func target(in root: URL) throws -> ConnectionTarget {
        let invalid = DatabaseReadError("invalid_target_config")
        guard let config, envPrefix == nil else { throw invalid }
        let file = root.appending(path: config).standardizedFileURL.resolvingSymlinksInPath()
        guard !config.isEmpty, !config.hasPrefix("/"), !config.utf8.contains(0),
              file.path.hasPrefix(root.path + "/"),
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size <= 1_048_576,
              let text = try? String(contentsOf: file, encoding: .utf8) else { throw invalid }
        let fields = try TargetFields(text, file: file)
        func field(_ name: String) throws -> String {
            guard !["password", "passwd", "pwd", "secret", "token"].contains(where: name.lowercased().hasSuffix),
                  let value = fields.value(name), !value.isEmpty,
                  !value.contains("$"), value.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
            return value
        }
        if requestsLocalRedis {
            guard connection == nil, purpose == nil, let key = urlKey ?? hostKey,
                  !fields.hasRedisAuthentication(near: key),
                  try accountKey.map(field) ?? "default" == "default" else { throw invalid }
            let address: String
            let index: String
            if let urlKey {
                guard hostKey == nil, portKey == nil, resourceKey == nil,
                      let url = try field(urlKey).wholeMatch(of: /rediss?:\/\/(localhost|127\.0\.0\.1|\[::1\])(:[0-9]{1,5})?(?:\/([0-9]*))?/.ignoresCase())
                else { throw invalid }
                address = String(url.1) + String(url.2 ?? "")
                index = url.3.flatMap { $0.isEmpty ? nil : String($0) } ?? "0"
            } else {
                let host = try field(key).lowercased()
                guard ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) else { throw invalid }
                let port = try portKey.map(field) ?? "6379"
                guard port.wholeMatch(of: /[0-9]{1,5}/) != nil else { throw invalid }
                address = (host == "::1" ? "[::1]" : host) + ":" + port
                index = try resourceKey.map(field) ?? "0"
            }
            let target = ConnectionTarget(kind: .redis, address: address, resource: index, account: "default")
            guard target.isComplete else { throw invalid }
            return target
        }
        guard let accountKey, passwordEnv != nil else { throw invalid }
        let account = try field(accountKey)
        let address: String
        let resource: String
        if let urlKey {
            guard hostKey == nil, portKey == nil, resourceKey == nil else { throw invalid }
            var url = try field(urlKey)
            if url.hasPrefix("jdbc:") { url.removeFirst(5) }
            if kind == .sqlServer, let separator = url.firstIndex(of: ";") {
                let options = url[url.index(after: separator)...].split(separator: ";")
                let databases = options.filter { $0.lowercased().hasPrefix("databasename=") }
                guard databases.count == 1, options.allSatisfy({
                    ["databasename", "encrypt", "trustservercertificate"].contains(
                        String($0.prefix { $0 != "=" }).lowercased())
                }) else { throw invalid }
                url = String(url[..<separator]) + "/" + databases[0].dropFirst("databaseName=".count)
            }
            let schemes: [ConnectionKind: Set<String>] = [
                .postgresql: ["postgres", "postgresql"], .sqlServer: ["sqlserver"],
                .mysql: ["mysql"], .redis: ["redis", "rediss"]
            ]
            guard let parts = URLComponents(string: url), let scheme = parts.scheme,
                  schemes[kind]?.contains(scheme.lowercased()) == true,
                  let host = parts.host, parts.user == nil, parts.password == nil, parts.fragment == nil,
                  parts.path.hasPrefix("/"), !parts.path.dropFirst().contains("/"),
                  (parts.queryItems ?? []).allSatisfy({
                      ["sslmode", "usessl", "characterencoding", "useunicode", "servertimezone",
                       "timezone", "currentschema", "applicationname", "stringtype",
                       "allowpublickeyretrieval", "rewritebatchedstatements"]
                        .contains($0.name.lowercased())
                  }) else { throw invalid }
            address = host + (parts.port.map { ":\($0)" } ?? "")
            resource = String(parts.path.dropFirst())
        } else {
            guard let hostKey, let resourceKey else { throw invalid }
            let host = try field(hostKey)
            address = host + (try portKey.map { ":" + (try field($0)) } ?? "")
            resource = try field(resourceKey)
        }
        let target = ConnectionTarget(kind: kind, address: address, resource: resource, account: account)
        guard target.isComplete else { throw invalid }
        return target
    }
}

extension ConnectionTarget {
    func programEnvironment(prefix: String) throws -> [String: String] {
        guard isComplete, let locator = URLComponents(string: "db://" + address), let host = locator.host,
              !host.isEmpty, !host.contains(where: \.isWhitespace),
              [host, resource, account].allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil })
        else { throw DatabaseReadError("invalid_target_config") }
        let name = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        return [prefix + "_HOST": name, prefix + "_PORT": String(locator.port ?? kind.defaultPort),
                prefix + "_DATABASE": resource, prefix + "_USER": account]
    }

    func matchesProgram(_ other: Self) -> Bool {
        guard kind == other.kind, isComplete, other.isComplete,
              account.utf8.elementsEqual(other.account.utf8), resource.utf8.elementsEqual(other.resource.utf8),
              let a = URLComponents(string: "db://" + address),
              let b = URLComponents(string: "db://" + other.address) else { return false }
        return a.host?.lowercased() == b.host?.lowercased() &&
            (a.port ?? kind.defaultPort) == (b.port ?? kind.defaultPort)
    }
}

/// Resolve only static, unambiguous keys. Never run a shell, load a driver or expand variables.
private struct TargetFields {
    private var values = [String: String]()

    init(_ text: String, file: URL) throws {
        let invalid = DatabaseReadError("invalid_target_config")
        let ext = file.pathExtension.lowercased()
        if ext == "json" {
            guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            else { throw invalid }
            try flatten(root, prefix: "")
            return
        }
        let yaml = ["yaml", "yml"].contains(ext)
        guard yaml || ext == "properties" || file.lastPathComponent == ".env" ||
              file.lastPathComponent.hasPrefix(".env.") || ext == "env" else { throw invalid }
        var path: [(indent: Int, key: String)] = []
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || (!yaml && line.hasPrefix("!")) { continue }
            if yaml {
                guard !raw.contains("\t"), line != "---", line != "...", !line.hasPrefix("<<:") else { throw invalid }
                if line.hasPrefix("- ") { continue }
            } else if line.hasPrefix("export ") { line.removeFirst(7) }
            guard let split = line.firstIndex(of: yaml ? ":" : "=") else { throw invalid }
            let key = line[..<split].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: split)...].trimmingCharacters(in: .whitespaces)
            if let comment = value.range(of: " #") { value = String(value[..<comment.lowerBound]) }
            if yaml {
                let indent = raw.prefix(while: { $0 == " " }).count
                while let last = path.last, last.indent >= indent { path.removeLast() }
                if value.isEmpty || value.hasPrefix("#") { path.append((indent, key)); continue }
            }
            if let first = value.first, first == "\"" || first == "'" {
                guard value.count >= 2, value.last == first else { throw invalid }
                value = String(value.dropFirst().dropLast())
            }
            let name = (path.map(\.key) + [key]).joined(separator: ".")
            guard values.updateValue(value, forKey: name) == nil else { throw invalid }
        }
    }

    private mutating func flatten(_ dict: [String: Any], prefix: String) throws {
        for (key, item) in dict {
            let name = prefix + key
            if let nested = item as? [String: Any] { try flatten(nested, prefix: name + ".") }
            else if let scalar = (item as? String) ?? (item as? NSNumber)?.stringValue {
                guard values.updateValue(scalar, forKey: name) == nil else {
                    throw DatabaseReadError("invalid_target_config")
                }
            }
        }
    }

    // Reject non-empty authentication fields in the same section or environment prefix.
    // Do not expand placeholders or include their contents in an error.
    func hasRedisAuthentication(near key: String) -> Bool {
        let name = key.lowercased()
        let prefix = name.lastIndex(where: { "._-".contains($0) }).map { String(name[...$0]) } ?? ""
        let auth = ["password", "passwd", "pwd", "pass", "secret", "token", "auth", "requirepass"]
        return values.contains { field, value in
            guard !value.isEmpty else { return false }
            let field = field.lowercased()
            let leaf = field.hasPrefix(prefix) ? String(field.dropFirst(prefix.count)) : field
            if ["username", "user"].contains(leaf) { return value != "default" }
            return auth.contains(leaf) || field == "rediscli_auth" ||
                auth.contains(where: { field == "redis_" + $0 || field == "redis." + $0 })
        }
    }

    func value(_ key: String) -> String? {
        guard !key.isEmpty, let value = values[key], !value.contains("\\"),
              !value.hasPrefix("*"), !value.hasPrefix("&"), !value.hasPrefix("!") else { return nil }
        return value
    }
}
