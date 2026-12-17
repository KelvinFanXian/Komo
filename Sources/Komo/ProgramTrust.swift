import Foundation

// Display metadata in the encrypted vault. Only confirmedPrograms is authoritative.
struct ProgramTrust: Codable, Sendable {
    let digest: Data
    let directory: String
    let directoryScope: Bool
    let sessionOnly: Bool
    var firstConfirmed: Date?
    var lastUsed: Date?
    var javaEntry: String?
    var javaRuntime: String?
}

struct TrustedProject: Identifiable {
    let directory: String
    let confirmations: [ProgramTrust]

    var javaEntry: String? { confirmations.first?.javaEntry }
    var id: String { directory + "\0" + (javaEntry ?? "") }
    var name: String { URL(fileURLWithPath: directory).lastPathComponent }
    var digests: Set<Data> { Set(confirmations.map(\.digest)) }
    var firstConfirmed: Date? {
        guard confirmations.allSatisfy({ $0.firstConfirmed != nil }) else { return nil }
        return confirmations.compactMap(\.firstConfirmed).min()
    }
    var lastUsed: Date? { confirmations.compactMap(\.lastUsed).max() }
    var scope: String {
        if javaEntry != nil { return "旧版 Java 单入口" }
        let scopes = Set(confirmations.map(\.directoryScope))
        return scopes.count > 1 ? "项目目录及固定命令" : (scopes.contains(true) ? "项目目录" : "固定命令")
    }
    var mode: String {
        let modes = Set(confirmations.map(\.sessionOnly))
        return modes.count > 1 ? "仅首次确认 / 本次会话" : (modes.contains(true) ? "仅限原会话" : "仅首次确认")
    }
}

extension PermitGrant {
    var trustedProjects: [TrustedProject] {
        let entries = Set(confirmedPrograms ?? [])
        let known = (programDetails ?? []).filter { entries.contains($0.digest) }
        return Dictionary(grouping: known) { $0.directory + "\0" + ($0.javaEntry ?? "") }
            .map { TrustedProject(directory: $0.value[0].directory, confirmations: $0.value) }
            .sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    var unlabelledConfirmationCount: Int {
        Set(confirmedPrograms ?? []).subtracting((programDetails ?? []).map(\.digest)).count
    }
}

struct ProgramTrustUpdate: Sendable {
    let directory: URL
    private let revision: UUID?
    private let changes: [UUID: (digests: [Data]?, details: [ProgramTrust]?)]

    init(directory: URL, registry: PermitRegistry, indices: [Int]) {
        self.directory = directory
        revision = registry.revision
        changes = Dictionary(uniqueKeysWithValues: indices.map {
            let grant = registry.grants[$0]
            return (grant.id, (grant.confirmedPrograms, grant.programDetails))
        })
    }

    func apply(to registry: inout PermitRegistry) {
        guard registry.revision == revision else { return }
        for index in registry.grants.indices {
            guard let change = changes[registry.grants[index].id] else { continue }
            registry.grants[index].confirmedPrograms = change.digests
            registry.grants[index].programDetails = change.details
        }
    }
}
