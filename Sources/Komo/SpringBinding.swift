import Foundation

struct SpringBinding: Codable {
    enum Style: String, Codable { case standard, dynamic }
    let binding: Style
    var name: String?
    var primary: Bool?
    var jdbcOptionsProfile: String?

    var key: String { name ?? "spring.datasource" }
    var valid: Bool {
        // Never silently drop required TLS or schema options.
        guard jdbcOptionsProfile == nil else { return false }
        switch binding {
        case .standard: return name == nil && primary == nil
        case .dynamic: return name?.wholeMatch(of: /[a-z][a-z0-9]{0,47}/) != nil
        }
    }

    static func validate(_ sources: [ProgramSource]) throws {
        let bindings = sources.compactMap(\.springBoot)
        guard !bindings.isEmpty else { return }
        guard bindings.count == sources.count, sources.allSatisfy({ $0.kind == .postgresql }),
              bindings.allSatisfy(\.valid),
              Set(bindings.map(\.key)).count == bindings.count,
              bindings.count == 1 && bindings[0].binding == .standard ||
              bindings.allSatisfy({ $0.binding == .dynamic }) && bindings.filter({ $0.primary == true }).count == 1
        else { throw DatabaseReadError("invalid_spring_binding") }
    }

    static func safeLiteral(_ value: String) -> Bool {
        !value.contains("${") && !value.contains("#{") && !value.hasPrefix("ENC(")
    }

    func properties(for target: ConnectionTarget) throws -> [String: String] {
        let invalid = DatabaseReadError("invalid_target_config")
        guard target.kind == .postgresql, target.isComplete,
              let parts = URLComponents(string: "db://" + target.address), let host = parts.host,
              host.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil || host.wholeMatch(of: /\[[a-fA-F0-9:.]+\]/) != nil,
              Self.safeLiteral(target.account), target.resource != ".", target.resource != "..",
              let path = target.resource.addingPercentEncoding(withAllowedCharacters:
                  CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))
        else { throw invalid }
        return ["url": "jdbc:postgresql://\(host):\(parts.port ?? target.kind.defaultPort)/\(path)",
                "username": target.account, "driver-class-name": "org.postgresql.Driver"]
    }

    static func environment(_ bindings: [SpringBinding], values: [String: [String: String]]) throws -> String {
        let config: [String: Any]
        if let primary = bindings.first(where: { $0.primary == true })?.name {
            config = ["dynamic": ["primary": primary, "datasource": values] as [String: Any]]
        } else if let standard = values["spring.datasource"] {
            config = standard
        } else { throw DatabaseReadError("invalid_spring_binding") }
        let data = try JSONSerialization.data(withJSONObject: ["spring": ["datasource": config]])
        return String(decoding: data, as: UTF8.self)
    }
}
