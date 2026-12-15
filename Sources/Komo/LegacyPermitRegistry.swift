import Foundation

extension PermitRegistry {
    /// Strip retired records before decoding database-only types. Never reinterpret
    /// an HTTP capability as a database permission, even when aliases are reused.
    static func upgradedData(_ data: Data) throws -> Data {
        typealias Record = [String: Any]
        guard var root = try JSONSerialization.jsonObject(with: data) as? Record,
              let version = root["version"] as? Int, (1...currentVersion).contains(version),
              let connections = root["connections"] as? [Record],
              let grants = root["grants"] as? [Record] else { throw PermitStorageError.invalidData }
        // Version 4 already contains database records only. Missing pausedAt means active.
        if version >= 4 { return data }

        func isAPI(_ record: Record) -> Bool {
            (record["target"] as? Record)?["kind"] as? String == "api"
        }
        let ids = connections.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) }
        guard Set(ids).count == connections.count else { throw PermitStorageError.invalidData }
        let obsolete = Set(zip(connections, ids).compactMap { isAPI($0.0) ? $0.1 : nil })
        let methods: Set<String> = ["api_read", "api_write", "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"]
        root["connections"] = connections.filter { !isAPI($0) }
        root["grants"] = grants.filter { grant in
            guard let id = (grant["connectionID"] as? String).flatMap(UUID.init(uuidString:)) else { return true }
            return !obsolete.contains(id) && !methods.contains(grant["operation"] as? String ?? "")
        }
        if var pause = root["pauseSettings"] as? Record, let groups = pause["groups"] as? [String] {
            pause["groups"] = groups.filter { $0 != "api" }
            root["pauseSettings"] = pause
        }
        if let groups = root["manuallyOrderedGroups"] as? [String] {
            root["manuallyOrderedGroups"] = groups.filter { $0 != "api" }
        }
        root["version"] = currentVersion
        root["revision"] = UUID().uuidString
        return try JSONSerialization.data(withJSONObject: root)
    }
}
