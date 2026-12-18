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

    @Published private(set) var favorites: [ServiceFavorite] = []
    @Published private(set) var capturing = Set<Int32>()
    @Published private(set) var starting = Set<UUID>()
    @Published private(set) var failures = [UUID: String]()
    @Published var draft: FavoriteDraft?
    private var launched = [UUID: Int32]()
    private var awaitingSince = [UUID: Date]()
    private let storage: PermitFile
    private var loaded = false

    init(storage: PermitFile = .local) {
        self.storage = storage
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
            for (id, pid) in launched {
                if let current = found.first(where: { $0.pid == pid }) {
                    if current.isListening || favorites.first(where: { $0.id == id })?.ports.isEmpty == true {
                        starting.remove(id)
                        awaitingSince[id] = nil
                        failures[id] = nil
                    }
                } else if kill(pid, 0) != 0 && errno == ESRCH {
                    launched[id] = nil
                    awaitingSince[id] = nil
                    if starting.remove(id) != nil { failures[id] = "进程已退出，请检查启动配置" }
                } else if let since = awaitingSince[id], Date().timeIntervalSince(since) > 20, failures[id] == nil {
                    failures[id] = "PID \(pid) 已启动，尚未发现监听端口"
                }
            }
            lastUpdated = Date()
        case .failure(let error):
            message = error.localizedDescription
        }
        isScanning = false
    }

    func startPolling() {
        guard pollingTask == nil else { return }
        loadFavorites()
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

extension MonitorStore {
    func loadFavorites() {
        do {
            favorites = try storage.favorites()
            loaded = true
        } catch { message = "无法读取收藏。请检查钥匙串和本机存储，原收藏已保留。" }
    }

    func favorite(for service: MonitoredService) -> ServiceFavorite? {
        favorites.first {
            ($0.worktree == service.worktree && $0.command == service.command && launched[$0.id] == service.pid)
                || $0.matches(service)
        }
    }

    var stoppedFavorites: [ServiceFavorite] {
        favorites.filter { item in
            if let rootFilter, item.worktree != rootFilter && !item.worktree.hasPrefix(rootFilter + "/") { return false }
            let key = "\(item.worktree)::\(item.command)::\(item.ports.map(String.init).joined(separator: ","))"
            guard !hiddenServices.contains(key) else { return false }
            return !services.contains { favorite(for: $0)?.id == item.id }
        }
    }

    func capture(_ service: MonitoredService) async {
        guard capturing.insert(service.pid).inserted else { return }
        defer { capturing.remove(service.pid) }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                let recipe = ProgramRuns.shared.recipe(for: service.pid)
                var draft = recipe == nil ? try FavoriteDraft.capture(service) : nil
                if draft != nil, service.runtime != .redis {
                    draft?.requiresGrant = try ProgramRuns.shared.previouslyManaged(service.pid)
                }
                guard let current = try ServiceScanner.scan(rootFilter: service.worktree).first(where: { $0.pid == service.pid }),
                      service.matchesForStop(current), current.branch == service.branch else { throw FavoriteError.changed }
                return (recipe, draft)
            }.value
            if let request = result.0 {
                try add(ServiceFavorite(service: service, request: request))
            } else { draft = result.1 }
        } catch { message = Self.explanation(error) }
    }

    func add(_ item: ServiceFavorite) throws {
        guard loaded, !favorites.contains(where: {
            $0.worktree == item.worktree && $0.branch == item.branch && $0.command == item.command &&
            $0.ports == item.ports && $0.jar == item.jar
        }) else { throw FavoriteError.unavailable }
        let updated = favorites + [item]
        try storage.saveFavorites(updated)
        favorites = updated
    }

    func remove(_ item: ServiceFavorite) {
        guard !starting.contains(item.id) else { return }
        do {
            let updated = favorites.filter { $0.id != item.id }
            try storage.saveFavorites(updated)
            favorites = updated
            failures[item.id] = nil
            launched[item.id] = nil
            awaitingSince[item.id] = nil
        } catch { message = "取消收藏失败，原收藏已保留。" }
    }

    func start(_ item: ServiceFavorite) async {
        guard stoppedFavorites.contains(where: { $0.id == item.id }), !isStopping,
              starting.insert(item.id).inserted else { return }
        failures[item.id] = nil
        do {
            let pid = try await Task.detached(priority: .userInitiated) { try item.launch() }.value
            launched[item.id] = pid
            awaitingSince[item.id] = Date()
            await refresh()
        } catch {
            starting.remove(item.id)
            failures[item.id] = Self.explanation(error)
            await refresh()
        }
    }

    static func explanation(_ error: Error) -> String {
        if let failure = error as? FavoriteError { return failure.localizedDescription }
        if let db = error as? DatabaseReadError {
            switch db.code {
            case "launch_not_confirmed": return "未确认启动"
            case "service_unavailable": return "连接许可服务不可用"
            case "invalid_project_scope", "invalid_spring_location": return "请核对项目入口和启动参数"
            case "port_in_use": return "端口已被占用"
            case "launch_failed": return "进程启动失败"
            default: return FavoriteError.authorization.localizedDescription
            }
        }
        return FavoriteError.failed.localizedDescription
    }
}
