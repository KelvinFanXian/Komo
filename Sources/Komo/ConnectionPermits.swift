import CryptoKit
import Darwin
import Foundation
import Security

enum ConnectionKind: String, CaseIterable, Codable, Identifiable {
    case postgresql, sqlServer, api

    var id: Self { self }

    var label: String {
        switch self {
        case .postgresql: "PostgreSQL"
        case .sqlServer: "SQL Server"
        case .api: "API"
        }
    }
}

enum PermitGroup: String, CaseIterable, Codable, Identifiable {
    case database, api

    var id: Self { self }

    init(kind: ConnectionKind) {
        self = kind == .api ? .api : .database
    }

    var title: String {
        switch self {
        case .database: "数据库"
        case .api: "API"
        }
    }
}

enum PermitPauseScope {
    case all, group, connection
}

private struct PermitPauseSettings: Codable {
    var all = false
    var groups: Set<PermitGroup> = []
}

enum PermitOperation: String, CaseIterable, Codable, Identifiable {
    case read, write, ddl
    case apiRead = "api_read", apiWrite = "api_write"
    case get = "GET", head = "HEAD", post = "POST", put = "PUT", patch = "PATCH", delete = "DELETE"

    var id: Self { self }

    var label: String {
        switch self {
        case .read: "数据库读"
        case .write: "数据库写"
        case .ddl: "DDL"
        case .apiRead: "读"
        case .apiWrite: "写"
        default: rawValue
        }
    }

    var isAPI: Bool { isAbstractAPI || usesHTTPRoute }
    var isAbstractAPI: Bool { self == .apiRead || self == .apiWrite }

    var usesHTTPRoute: Bool {
        switch self {
        case .get, .head, .post, .put, .patch, .delete: true
        default: false
        }
    }
}

struct PermitCapability: Codable, Hashable, Identifiable {
    let operation: PermitOperation
    var route = ""

    var id: Self { self }

    var label: String { route.isEmpty ? operation.label : "\(operation.label) \(route)" }
}

struct ConnectionTarget: Codable, Equatable {
    var kind: ConnectionKind = .postgresql
    var environment = ""
    var address = ""
    var resource = ""
    var account = ""

    var isComplete: Bool {
        guard [resource, account].allSatisfy({
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }), !address.contains(where: \.isWhitespace) else { return false }
        let locator = kind == .api ? address : "database://\(address)"
        guard let parts = URLComponents(string: locator), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
            return false
        }
        if let port = parts.port, !(1...65535).contains(port) { return false }
        return kind == .api ? ["https", "http"].contains(parts.scheme?.lowercased() ?? "") : parts.path.isEmpty
    }
}

struct ImportedAuthorization: Codable, Equatable {
    struct Field: Codable, Equatable {
        let label: String
        let value: String
    }

    let title: String
    let fields: [Field]
}

struct PermitConnection: Codable, Identifiable {
    var id = UUID()
    var alias = ""
    var displayName: String?
    var target = ConnectionTarget()
    var targetRevision = UUID()
    var credentialID: UUID?
    var paused = false
    var importedAuthorization: ImportedAuthorization?
    var disabledCapabilities: Set<PermitCapability>?

    func isEnabled(_ capability: PermitCapability) -> Bool {
        !(disabledCapabilities?.contains(capability) ?? false)
    }

    mutating func setEnabled(_ enabled: Bool, for capability: PermitCapability) {
        var disabled = disabledCapabilities ?? []
        if enabled {
            disabled.remove(capability)
        } else {
            disabled.insert(capability)
        }
        disabledCapabilities = disabled.isEmpty ? nil : disabled
    }

    var group: PermitGroup { PermitGroup(kind: target.kind) }
    var canAuthorize: Bool { group == .api || target.isComplete }

    var displayTitle: String {
        if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        return importedAuthorization?.title ?? alias
    }

    var isValid: Bool {
        !alias.isEmpty && alias.utf8.count <= 64 && alias.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        } && (target.isComplete || (credentialID == nil && (group == .api || importedAuthorization != nil)))
    }
}

struct PermitGrant: Codable, Identifiable {
    var id = UUID()
    let connectionID: UUID
    let targetRevision: UUID
    var operation: PermitOperation
    var route = ""
    var purpose = ""
    var batch = ""
    var source: String
    var expiresAt: Date
    let grantedAt: Date
    var revokedAt: Date?

    var capability: PermitCapability { PermitCapability(operation: operation, route: route) }

    func isCurrent(for connection: PermitConnection, at date: Date) -> Bool {
        connectionID == connection.id && targetRevision == connection.targetRevision &&
        grantedAt <= date && date < expiresAt && revokedAt == nil
    }

    func request(for alias: String) -> PermitRequest {
        PermitRequest(connection: alias, operation: operation, route: route.isEmpty ? nil : route,
                      purpose: purpose, batch: operation.usesHTTPRoute && !batch.isEmpty ? batch : nil)
    }

    var isValid: Bool {
        request(for: "").hasValidScope && !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && expiresAt > grantedAt
    }
}

struct PermitRequest: Codable {
    let connection: String
    let operation: PermitOperation
    var route: String?
    let purpose: String
    var batch: String?

    var hasValidScope: Bool {
        guard !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let route = route ?? ""
        // Older database requests can still carry a batch. Only legacy HTTP permits use it.
        if !operation.isAPI { return route.isEmpty }
        if operation.usesHTTPRoute {
            guard route.hasPrefix("/"), !route.hasPrefix("//"),
                  !route.contains(where: { $0.isWhitespace || $0 == "?" || $0 == "#" }) else { return false }
        } else if !route.isEmpty {
            return false
        }
        let batch = batch ?? ""
        return batch.isEmpty || (operation.usesHTTPRoute &&
            !batch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

enum PermitDecision: String, Codable {
    case allowed
    case invalidRequest = "invalid_request"
    case unknownConnection = "unknown_connection"
    case paused
    case incompleteTarget = "incomplete_target"
    case apiScopeRequired = "api_scope_required"
    case wrongOperation = "wrong_operation"
    case noGrant = "no_valid_grant"
    case disabledCapability = "capability_disabled"
    case missingCredential = "missing_credential"
    case serviceUnavailable = "service_unavailable"
    case localStateUnavailable = "local_state_unavailable"
}

struct PermitRegistry: Codable {
    fileprivate static let currentVersion = 3
    fileprivate(set) var version = Self.currentVersion
    var revision: UUID?
    var connections: [PermitConnection] = []
    var grants: [PermitGrant] = []
    private var pauseSettings: PermitPauseSettings?
    private var manuallyOrderedGroups: Set<PermitGroup>?

    func orderedConnections(in group: PermitGroup) -> [PermitConnection] {
        let matching = connections.filter { $0.group == group }
        if manuallyOrderedGroups?.contains(group) == true { return matching }
        return matching.sorted { $0.alias.localizedStandardCompare($1.alias) == .orderedAscending }
    }

    mutating func moveConnection(_ id: UUID, to targetID: UUID) -> Bool {
        guard id != targetID, let group = connections.first(where: { $0.id == id })?.group else { return false }
        var ordered = orderedConnections(in: group)
        guard let source = ordered.firstIndex(where: { $0.id == id }),
              let target = ordered.firstIndex(where: { $0.id == targetID }) else { return false }
        let moving = ordered.remove(at: source)
        ordered.insert(moving, at: target)
        let groupIndices = connections.indices.filter { connections[$0].group == group }
        for (index, connection) in zip(groupIndices, ordered) {
            connections[index] = connection
        }
        manuallyOrderedGroups = (manuallyOrderedGroups ?? []).union([group])
        return true
    }

    var allPaused: Bool { pauseSettings?.all ?? false }

    func isPaused(_ group: PermitGroup) -> Bool {
        pauseSettings?.groups.contains(group) ?? false
    }

    mutating func setAllPaused(_ paused: Bool) {
        var settings = pauseSettings ?? PermitPauseSettings()
        settings.all = paused
        pauseSettings = settings
    }

    mutating func setPaused(_ paused: Bool, for group: PermitGroup) {
        var settings = pauseSettings ?? PermitPauseSettings()
        if paused {
            settings.groups.insert(group)
        } else {
            settings.groups.remove(group)
        }
        pauseSettings = settings
    }

    func pauseScope(for connection: PermitConnection) -> PermitPauseScope? {
        if allPaused { return .all }
        if isPaused(connection.group) { return .group }
        return connection.paused ? .connection : nil
    }

    @discardableResult
    mutating func revoke(_ grantIDs: Set<UUID>, for connection: PermitConnection, at date: Date) -> Bool {
        var revoked = false
        for index in grants.indices where grantIDs.contains(grants[index].id) {
            if grants[index].isCurrent(for: connection, at: date) {
                grants[index].revokedAt = date
                revoked = true
            }
        }
        return revoked
    }

    mutating func applyGrant(_ grant: PermitGrant, replacing previousID: UUID?, at date: Date,
                             enablingCapability: Bool = false) -> Bool {
        guard let index = connections.firstIndex(where: { $0.id == grant.connectionID }) else { return false }
        let connection = connections[index]
        guard connection.target.isComplete || grant.operation.isAbstractAPI,
              grant.isValid, grant.isCurrent(for: connection, at: date),
              grant.operation.isAPI == (connection.group == .api),
              !grants.contains(where: { $0.id == grant.id }) else { return false }
        if let previousID, !revoke([previousID], for: connection, at: date) { return false }
        if enablingCapability && !connection.isEnabled(grant.capability) {
            let olderScopes = grants.filter { $0.capability == grant.capability && $0.isCurrent(for: connection, at: date) }
            revoke(Set(olderScopes.map(\.id)), for: connection, at: date)
            connections[index].setEnabled(true, for: grant.capability)
        }
        grants.append(grant)
        return true
    }

    func decision(for request: PermitRequest, at now: Date, credentialExists: (UUID) -> Bool) -> PermitDecision {
        guard request.hasValidScope else { return .invalidRequest }
        guard let connection = connections.first(where: { $0.alias == request.connection }) else {
            return .unknownConnection
        }
        guard pauseScope(for: connection) == nil else { return .paused }
        guard connection.target.isComplete || (connection.group == .api && request.operation.isAbstractAPI) else {
            return .incompleteTarget
        }
        guard request.operation.isAPI == (connection.target.kind == .api) else { return .wrongOperation }
        let capability = PermitCapability(operation: request.operation, route: request.route ?? "")
        guard grants.contains(where: {
            $0.isCurrent(for: connection, at: now) && $0.capability == capability &&
            $0.purpose == request.purpose && (!request.operation.isAPI || $0.batch == (request.batch ?? ""))
        }) else { return .noGrant }
        guard connection.isEnabled(capability) else { return .disabledCapability }
        if request.operation.isAbstractAPI { return .apiScopeRequired }
        guard let credentialID = connection.credentialID, credentialExists(credentialID) else {
            return .missingCredential
        }
        return .allowed
    }

    var isValid: Bool {
        (1...Self.currentVersion).contains(version) &&
        Set(connections.map(\.id)).count == connections.count &&
        Set(connections.map(\.alias)).count == connections.count &&
        Set(grants.map(\.id)).count == grants.count &&
        connections.allSatisfy(\.isValid) && grants.allSatisfy(\.isValid)
    }
}

enum PermitStorageError: LocalizedError {
    case unsafePermissions, invalidData, writeFailed, staleEdit, keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unsafePermissions: "本地许可文件或目录的所有者、类型或权限不符。"
        case .invalidData: "本地许可记录无效，已暂停读取和修改。"
        case .writeFailed: "无法保存本地许可记录。"
        case .staleEdit: "其他窗口已保存许可。请重新打开连接许可窗口后再编辑。"
        case .keychain(let status): "本机钥匙串操作失败（\(status)）。"
        }
    }
}

struct PermitFile {
    let directory: URL
    let keys: RegistryKeyStore
    private static let magic = Data("KomoVault1".utf8)

    static var local: Self {
        let support = URL.applicationSupportDirectory
        return Self(directory: support.appending(path: "Komo", directoryHint: .isDirectory)
            .appending(path: "ConnectionPermits", directoryHint: .isDirectory), keys: .local)
    }

    private var file: URL { directory.appending(path: "registry.json", directoryHint: .notDirectory) }

    // Run before the service starts. Normal reads never decode an unsealed registry.
    func prepare() throws {
        guard try validate(directory, type: S_IFDIR, mode: 0o700) else { return }
        try locked {
            guard try validate(file, type: S_IFREG, mode: 0o600) else { return }
            let data = try Data(contentsOf: file)
            if data.starts(with: Self.magic) {
                guard let material = try keys.read(), [32, 64].contains(material.count) else {
                    throw PermitStorageError.invalidData
                }
                let key = Data(material.prefix(32))
                _ = try decode(open(data, key: SymmetricKey(data: key)))
                if material.count == 64 { try keys.finishMigration(key) }
            } else {
                _ = try decode(data)
                let key = try keys.prepare(legacy: data)
                try persist(data, key: SymmetricKey(data: key))
                try keys.finishMigration(key)
            }
        }
    }

    private func decode(_ data: Data) throws -> PermitRegistry {
        let registry = try JSONDecoder().decode(PermitRegistry.self, from: data)
        guard registry.isValid else { throw PermitStorageError.invalidData }
        return registry
    }

    private func open(_ data: Data, key: SymmetricKey) throws -> Data {
        guard data.starts(with: Self.magic) else { throw PermitStorageError.invalidData }
        let box = try AES.GCM.SealedBox(combined: data.dropFirst(Self.magic.count))
        return try AES.GCM.open(box, using: key, authenticating: Self.magic)
    }

    func load() throws -> PermitRegistry {
        guard try validate(directory, type: S_IFDIR, mode: 0o700) else { return PermitRegistry() }
        guard try validate(file, type: S_IFREG, mode: 0o600) else { return PermitRegistry() }
        return try decode(open(Data(contentsOf: file), key: keys.key()))
    }

    func save(_ registry: PermitRegistry) throws -> PermitRegistry {
        guard registry.isValid else { throw PermitStorageError.invalidData }
        return try locked {
            guard try load().revision == registry.revision else { throw PermitStorageError.staleEdit }
            var saved = registry
            saved.version = PermitRegistry.currentVersion
            saved.revision = UUID()
            let key = try keys.prepare(legacy: nil)
            try persist(JSONEncoder().encode(saved), key: SymmetricKey(data: key))
            return saved
        }
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        let manager = FileManager.default
        if try !validate(directory, type: S_IFDIR, mode: 0o700) {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        }
        guard try validate(directory, type: S_IFDIR, mode: 0o700) else { throw PermitStorageError.unsafePermissions }
        let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw PermitStorageError.writeFailed }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw PermitStorageError.writeFailed }
        return try body()
    }

    private func persist(_ plaintext: Data, key: SymmetricKey) throws {
        guard let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: Self.magic).combined else {
            throw PermitStorageError.writeFailed
        }
        let manager = FileManager.default
        var backupDirectory = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try backupDirectory.setResourceValues(attributes)
        let temporary = directory.appending(path: UUID().uuidString)
        defer { try? manager.removeItem(at: temporary) }
        guard manager.createFile(atPath: temporary.path, contents: Self.magic + sealed, attributes: [.posixPermissions: 0o600]),
              try validate(temporary, type: S_IFREG, mode: 0o600),
              try open(Data(contentsOf: temporary), key: key) == plaintext,
              rename(temporary.path, file.path) == 0 else { throw PermitStorageError.writeFailed }
    }

    private func validate(_ url: URL, type: mode_t, mode: mode_t) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw PermitStorageError.unsafePermissions
        }
        guard info.st_uid == geteuid(),
              info.st_mode & S_IFMT == type,
              info.st_mode & 0o777 == mode else { throw PermitStorageError.unsafePermissions }
        return true
    }
}

enum PermitKeychain {
    private static func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.kelvin.kmonitor.connection-permit",
            kSecAttrAccount as String: id.uuidString,
            kSecAttrSynchronizable as String: false
        ]
    }

    static func insert(_ secret: String, id: UUID) throws {
        var attributes = query(id)
        attributes[kSecValueData as String] = Data(secret.utf8)
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw PermitStorageError.keychain(status) }
    }

    static func exists(_ id: UUID) -> Bool {
        var attributes = query(id)
        attributes[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        return SecItemCopyMatching(attributes as CFDictionary, &result) == errSecSuccess
    }

    static func read(_ id: UUID) throws -> String {
        var attributes = query(id)
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        guard status == errSecSuccess else { throw PermitStorageError.keychain(status) }
        guard let data = result as? Data, let secret = String(data: data, encoding: .utf8),
              !secret.isEmpty, !secret.utf8.contains(0) else {
            throw PermitStorageError.invalidData
        }
        return secret
    }

    static func remove(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PermitStorageError.keychain(status)
        }
    }
}

enum PermitCommand {
    static func run(arguments: ArraySlice<String>) -> Int32 {
        guard Array(arguments) == ["check"] else {
            FileHandle.standardError.write(Data("用法：Komo permit check < 请求.json\n".utf8))
            return 64
        }
        let decision = PermitServiceClient().check(readRequest())
        let allowed = decision == .allowed
        print("{\"allowed\":\(allowed),\"decision\":\"\(decision.rawValue)\"}")
        return allowed ? 0 : 1
    }

    private static func readRequest() -> Data {
        let limit = 16_384
        var input = Data()
        do {
            while let chunk = try FileHandle.standardInput.read(upToCount: limit + 1 - input.count), !chunk.isEmpty {
                input.append(chunk)
                if input.count > limit { return Data() }
            }
            return input
        } catch {
            return Data()
        }
    }
}
