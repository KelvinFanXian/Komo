import CryptoKit
import Darwin
import Foundation
import Security

enum ConnectionKind: String, CaseIterable, Codable, Identifiable {
    case postgresql, sqlServer, mysql, redis

    var id: Self { self }

    var directOperations: [PermitOperation] {
        self == .redis ? [.read, .write] : [.read, .write, .ddl]
    }

    var operations: [PermitOperation] { self == .redis ? directOperations : directOperations + [.program] }

    var defaultPort: Int {
        switch self {
        case .postgresql: 5432
        case .sqlServer: 1433
        case .mysql: 3306
        case .redis: 6379
        }
    }

    var newTarget: ConnectionTarget {
        self == .redis ? ConnectionTarget(kind: self, resource: "0", account: "default") : ConnectionTarget(kind: self)
    }

    var label: String {
        switch self {
        case .postgresql: "PostgreSQL"
        case .sqlServer: "SQL Server"
        case .mysql: "MySQL"
        case .redis: "Redis"
        }
    }
}

enum PermitGroup: String, CaseIterable, Codable, Identifiable {
    case database, redis

    var id: Self { self }

    init(kind: ConnectionKind) {
        self = kind == .redis ? .redis : .database
    }

    var title: String {
        switch self {
        case .database: "关系型数据库"
        case .redis: "Redis"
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
    case read, write, ddl, program

    var authorizationTitle: String { self == .program ? "程序授权" : "直接授权" }
    var displayTitle: String { self == .program ? authorizationTitle : "\(authorizationTitle) · \(label)" }

    var defaultPurpose: String { self == .program ? "program" : "check" }

    var id: Self { self }

    var label: String {
        switch self {
        case .read: "数据库读"
        case .write: "数据库写"
        case .ddl: "DDL"
        case .program: "程序运行"
        }
    }
}

struct PermitCapability: Codable, Hashable, Identifiable {
    let operation: PermitOperation

    var id: Self { self }

    var label: String { operation.label }
}

struct ConnectionTarget: Codable, Equatable {
    var kind: ConnectionKind = .postgresql
    var environment = ""
    var address = ""
    var resource = ""
    var account = ""

    var resourceLabel: String { kind == .redis ? "库编号" : "数据库" }

    var isComplete: Bool {
        if kind == .redis {
            guard let index = Int32(resource), index >= 0, String(index) == resource else { return false }
        }
        guard [resource, account].allSatisfy({
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.utf8.contains(0)
        }), !address.contains(where: \.isWhitespace) else { return false }
        let locator = "database://\(address)"
        guard let parts = URLComponents(string: locator), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
            return false
        }
        if let port = parts.port, !(1...65535).contains(port) { return false }
        return parts.path.isEmpty && !address.hasSuffix(":") && !host.contains(",") && !host.contains("/")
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
    var target = ConnectionTarget() {
        didSet { if target != oldValue { serverCertificate = nil } }
    }
    var serverCertificate: Data?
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
    var canAuthorize: Bool { target.isComplete }

    var displayTitle: String {
        if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        return importedAuthorization?.title ?? alias
    }

    var isValid: Bool {
        if let serverCertificate {
            guard target.kind == .sqlServer, target.isComplete,
                  (1...ServerCertificate.derLimit).contains(serverCertificate.count) else { return false }
        }
        return !alias.isEmpty && alias.utf8.count <= 64 && alias.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        } && (target.isComplete || (credentialID == nil && importedAuthorization != nil))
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
    var pausedAt: Date?
    var confirmedPrograms: [Data]?
    var programDetails: [ProgramTrust]?

    // Pausing blocks use, but the grant remains current for editing and revocation.
    var isPaused: Bool { pausedAt != nil }

    var capability: PermitCapability { PermitCapability(operation: operation) }

    func isCurrent(for connection: PermitConnection, at date: Date) -> Bool {
        connection.target.kind.operations.contains(operation) &&
        connectionID == connection.id && targetRevision == connection.targetRevision &&
        grantedAt <= date && date < expiresAt && revokedAt == nil
    }

    func request(for alias: String) -> PermitRequest {
        PermitRequest(connection: alias, operation: operation, purpose: purpose)
    }

    var isValid: Bool {
        route.isEmpty && request(for: "").hasValidScope && !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && expiresAt > grantedAt
    }
}

struct PermitRequest: Codable {
    let connection: String
    let operation: PermitOperation
    var route: String?
    let purpose: String
    var batch: String?

    init(connection: String, operation: PermitOperation, route: String? = nil, purpose: String,
         batch: String? = nil) {
        self.connection = connection
        self.operation = operation
        self.route = route
        self.purpose = purpose
        self.batch = batch
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let operation = try values.decode(PermitOperation.self, forKey: .operation)
        self.init(connection: try values.decode(String.self, forKey: .connection), operation: operation,
                  route: try values.decodeIfPresent(String.self, forKey: .route),
                  purpose: try values.contains(.purpose) ? values.decode(String.self, forKey: .purpose)
                      : operation.defaultPurpose,
                  batch: try values.decodeIfPresent(String.self, forKey: .batch))
    }

    var hasValidScope: Bool {
        (route ?? "").isEmpty && !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

enum PermitDecision: String, Codable {
    case allowed
    case invalidRequest = "invalid_request"
    case unknownConnection = "unknown_connection"
    case paused
    case incompleteTarget = "incomplete_target"
    case wrongOperation = "wrong_operation"
    case noGrant = "no_valid_grant"
    case disabledCapability = "capability_disabled"
    case missingCredential = "missing_credential"
    case serviceUnavailable = "service_unavailable"
    case localStateUnavailable = "local_state_unavailable"
}

struct PermitRegistry: Codable {
    // Older clients must not silently ignore a pinned certificate.
    static let currentVersion = 6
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

    mutating func setGrantPaused(_ paused: Bool, id: UUID, at date: Date) -> Bool {
        guard let index = grants.firstIndex(where: { $0.id == id }),
              let connection = connections.first(where: { $0.id == grants[index].connectionID }),
              grants[index].isCurrent(for: connection, at: date) else { return false }
        grants[index].pausedAt = paused ? date : nil
        return true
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

    mutating func deleteConnection(_ id: UUID) -> Bool {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return false }
        connections.remove(at: index)
        grants.removeAll { $0.connectionID == id }
        return true
    }

    func referencesCredential(_ id: UUID) -> Bool {
        connections.contains { $0.credentialID == id }
    }

    mutating func applyGrant(_ grant: PermitGrant, replacing previousID: UUID?, at date: Date,
                             enablingCapability: Bool = false) -> Bool {
        guard let index = connections.firstIndex(where: { $0.id == grant.connectionID }) else { return false }
        let connection = connections[index]
        guard connection.target.isComplete, connection.target.kind.operations.contains(grant.operation),
              grant.isValid, grant.isCurrent(for: connection, at: date),
              !grants.contains(where: { $0.id == grant.id }) else { return false }
        var grant = grant
        if let previousID {
            guard let previous = grants.first(where: { $0.id == previousID }),
                  revoke([previousID], for: connection, at: date) else { return false }
            grant.pausedAt = previous.pausedAt
        }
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
        guard connection.target.isComplete else { return .incompleteTarget }
        guard connection.target.kind.operations.contains(request.operation) else { return .wrongOperation }
        let capability = PermitCapability(operation: request.operation)
        let matching = grants.filter {
            $0.isCurrent(for: connection, at: now) && $0.capability == capability &&
            $0.purpose == request.purpose
        }
        guard !matching.isEmpty else { return .noGrant }
        guard connection.isEnabled(capability) else { return .disabledCapability }
        guard matching.contains(where: { !$0.isPaused }) else { return .paused }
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
                let secret = SymmetricKey(data: key)
                let original = try open(data, key: secret)
                let upgraded = try PermitRegistry.upgradedData(original)
                _ = try decode(upgraded)
                if upgraded != original { try replaceLegacy(upgraded, key: secret) }
                if material.count == 64 { try keys.finishMigration(key) }
            } else {
                let upgraded = try PermitRegistry.upgradedData(data)
                _ = try decode(upgraded)
                let key = try keys.prepare(legacy: data)
                try replaceLegacy(upgraded, key: SymmetricKey(data: key)) {
                    try keys.finishMigration(key)
                }
            }
            let backup = directory.appending(path: ".upgrade-backup")
            if try validate(backup, type: S_IFREG, mode: 0o600), unlink(backup.path) != 0 {
                throw PermitStorageError.writeFailed
            }
        }
    }

    // Keep the previous inode until both the vault and its key have been verified.
    private func replaceLegacy(_ data: Data, key: SymmetricKey, finish: () throws -> Void = {}) throws {
        let backup = directory.appending(path: ".upgrade-backup")
        if try validate(backup, type: S_IFREG, mode: 0o600) {
            // Retry after an interrupted upgrade only when the backup is the original inode.
            var original = stat()
            var saved = stat()
            guard lstat(file.path, &original) == 0, lstat(backup.path, &saved) == 0,
                  original.st_dev == saved.st_dev, original.st_ino == saved.st_ino else {
                throw PermitStorageError.invalidData
            }
        } else {
            guard link(file.path, backup.path) == 0 else { throw PermitStorageError.writeFailed }
        }
        do {
            try persist(data, key: key)
            guard try open(Data(contentsOf: file), key: key) == data else { throw PermitStorageError.writeFailed }
            try finish()
        } catch {
            guard rename(backup.path, file.path) == 0 else { throw PermitStorageError.writeFailed }
            throw error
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

    func verifiedTLSRegistry(for expected: PermitConnection) throws -> PermitRegistry {
        let saved = try load()
        guard let connection = saved.connections.first(where: { $0.id == expected.id }),
              connection.alias == expected.alias, connection.targetRevision == expected.targetRevision,
              connection.target == expected.target, connection.serverCertificate == expected.serverCertificate else {
            throw PermitStorageError.staleEdit
        }
        return saved
    }

    // Confirmation metadata is owned by the desktop. Merge it under the same lock so
    // a connection editor opened before the prompt cannot lose or restore a confirmation.
    static let trustChanged = Notification.Name("Komo.programTrustChanged")

    func rememberProgram(_ trust: ProgramTrust, grants: Set<UUID>) throws {
        try updateTrust(trust, grants: grants, confirming: true)
    }

    // An old fingerprint can be annotated, never added, on a successful launch.
    func recordProgramUse(_ trust: ProgramTrust, grants: Set<UUID>) throws {
        try updateTrust(trust, grants: grants, confirming: false)
    }

    private func updateTrust(_ trust: ProgramTrust, grants: Set<UUID>, confirming: Bool) throws {
        try locked {
            let key = try keys.key()
            guard try validate(file, type: S_IFREG, mode: 0o600) else { throw PermitStorageError.staleEdit }
            var current = try decode(open(Data(contentsOf: file), key: key))
            let indices = current.grants.indices.filter { grants.contains(current.grants[$0].id) }
            guard !grants.isEmpty, indices.count == grants.count else { throw PermitStorageError.staleEdit }
            for index in indices {
                let grant = current.grants[index]
                guard grant.operation == .program, !grant.isPaused, grant.revokedAt == nil,
                      grant.expiresAt > Date() else { throw PermitStorageError.staleEdit }
                var entries = grant.confirmedPrograms ?? []
                if !entries.contains(trust.digest) {
                    guard confirming else { throw PermitStorageError.staleEdit }
                    entries.append(trust.digest)
                }
                let retained = Array(entries.suffix(128))
                let details = grant.programDetails ?? []
                var detail = trust
                if !confirming {
                    let previous = details.first { $0.digest == trust.digest }
                    detail.firstConfirmed = previous?.firstConfirmed
                    if let last = previous?.lastUsed, last > (trust.lastUsed ?? .distantPast) {
                        detail.lastUsed = last
                    }
                }
                current.grants[index].confirmedPrograms = retained
                current.grants[index].programDetails = details.filter {
                    retained.contains($0.digest) && $0.digest != trust.digest
                } + [detail]
            }
            try persist(JSONEncoder().encode(current), key: key)
            // Publish just the affected display rows in commit order. Refreshing the
            // open panel must not cause another Keychain lookup or replace an edit.
            let change = ProgramTrustUpdate(directory: directory, registry: current, indices: indices)
            NotificationCenter.default.post(name: Self.trustChanged, object: change)
        }
    }

    // The same fingerprint on multiple grants represents a single multi-source launch.
    func forgetProject(_ project: TrustedProject, grantID: UUID) throws -> PermitRegistry {
        try locked {
            var current = try load()
            guard let grant = current.grants.first(where: { $0.id == grantID && $0.operation == .program }),
                  let latest = grant.trustedProjects.first(where: { $0.id == project.id }),
                  latest.digests == project.digests else { throw PermitStorageError.staleEdit }
            for index in current.grants.indices {
                current.grants[index].confirmedPrograms?.removeAll { latest.digests.contains($0) }
                current.grants[index].programDetails?.removeAll { latest.digests.contains($0.digest) }
            }
            current.revision = UUID()
            try persist(JSONEncoder().encode(current), key: keys.key())
            return current
        }
    }

    func save(_ registry: PermitRegistry, resetting confirmations: Set<UUID> = []) throws -> PermitRegistry {
        guard registry.isValid else { throw PermitStorageError.invalidData }
        return try locked {
            let latest = try load()
            guard latest.revision == registry.revision else { throw PermitStorageError.staleEdit }
            var saved = registry
            let remembered = Dictionary(uniqueKeysWithValues: latest.grants.map { ($0.id, $0) })
            for index in saved.grants.indices {
                let grant = saved.grants[index]
                let keep = grant.operation == .program && grant.revokedAt == nil && !confirmations.contains(grant.id)
                saved.grants[index].confirmedPrograms = keep ? remembered[grant.id]?.confirmedPrograms : nil
                saved.grants[index].programDetails = keep ? remembered[grant.id]?.programDetails : nil
            }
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

    // Keep launch recipes outside the permit registry and execution journal.
    private var favoriteFile: URL { directory.appending(path: "favorites.sealed") }

    func favorites() throws -> [ServiceFavorite] {
        guard try validate(directory, type: S_IFDIR, mode: 0o700),
              try validate(favoriteFile, type: S_IFREG, mode: 0o600) else { return [] }
        let data = try open(Data(contentsOf: favoriteFile), key: keys.key())
        return try JSONDecoder().decode([ServiceFavorite].self, from: data)
    }

    func saveFavorites(_ favorites: [ServiceFavorite]) throws {
        try locked {
            let key = try keys.prepare(legacy: nil)
            try persist(JSONEncoder().encode(favorites), key: SymmetricKey(data: key), destination: favoriteFile)
        }
    }

    private func persist(_ plaintext: Data, key: SymmetricKey, destination: URL? = nil) throws {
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
              rename(temporary.path, (destination ?? file).path) == 0 else { throw PermitStorageError.writeFailed }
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

    static func readRequest(limit: Int = 16_384) -> Data {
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
