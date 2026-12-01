import AppKit
import Foundation

@MainActor
final class MonitorStore: ObservableObject {
    @Published private(set) var services: [MonitoredService] = []
    private var isScanning = false
    @Published private(set) var isStopping = false
    @Published private(set) var lastUpdated: Date?
    @Published var message: String?
    @Published var rootFilter: String? {
        didSet { UserDefaults.standard.set(rootFilter, forKey: "rootFilter") }
    }
    @Published private(set) var hiddenServices: Set<String>
    private var pollingTask: Task<Void, Never>?

    init() {
        rootFilter = UserDefaults.standard.string(forKey: "rootFilter")
        hiddenServices = Set(UserDefaults.standard.stringArray(forKey: "hiddenServices") ?? [])
    }

    var visibleServices: [MonitoredService] {
        services.filter { !hiddenServices.contains(hideKey(for: $0)) }
    }

    var groups: [ServiceGroup] {
        Array(Set(visibleServices.map(\.group))).sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            if order != .orderedSame { return order == .orderedAscending }
            return $0.sortKey < $1.sortKey
        }
    }

    func services(in group: ServiceGroup, matching search: String) -> [MonitoredService] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return visibleServices.filter { service in
            guard service.group == group else { return false }
            guard !query.isEmpty else { return true }
            return [service.repositoryName, service.worktree, service.command, group.title,
                    service.ports.map(String.init).joined(separator: ",")]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    func refresh() async {
        guard !isScanning else { return }
        isScanning = true
        let filter = rootFilter
        let result = await Task.detached(priority: .utility) {
            Result { try ServiceScanner.scan(rootFilter: filter) }
        }.value
        switch result {
        case .success(let found):
            if services != found { services = found }
            lastUpdated = Date()
        case .failure(let error):
            message = error.localizedDescription
        }
        isScanning = false
    }

    func startPolling() {
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            let clock = ContinuousClock()
            while !Task.isCancelled {
                let nextTick = clock.now.advanced(by: .seconds(1))
                if let self {
                    await self.refresh()
                } else {
                    break
                }
                do {
                    try await clock.sleep(until: nextTick)
                } catch {
                    break
                }
            }
        }
    }

    func chooseRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "监控此目录"
        if panel.runModal() == .OK, let path = panel.url?.path {
            rootFilter = path
            Task { await refresh() }
        }
    }

    func clearRoot() {
        rootFilter = nil
        Task { await refresh() }
    }

    func hide(_ service: MonitoredService) {
        hiddenServices.insert(hideKey(for: service))
        UserDefaults.standard.set(Array(hiddenServices).sorted(), forKey: "hiddenServices")
    }

    func restoreHidden() {
        hiddenServices.removeAll()
        UserDefaults.standard.removeObject(forKey: "hiddenServices")
    }

    private func hideKey(for service: MonitoredService) -> String {
        "\(service.worktree)::\(service.command)::\(service.ports.map(String.init).joined(separator: ","))"
    }

    func stop(_ targets: [MonitoredService]) async {
        guard !isStopping, !targets.isEmpty else { return }
        isStopping = true
        var failures: [String] = []
        for service in targets {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try ServiceController.stop(service) }
            }.value
            if case .failure(let error) = result {
                failures.append("\(service.repositoryName)：\(error.localizedDescription)")
            }
        }
        isStopping = false
        await refresh()
        if !failures.isEmpty { message = failures.joined(separator: "\n") }
    }
}
