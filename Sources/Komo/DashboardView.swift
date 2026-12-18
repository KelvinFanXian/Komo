import AppKit
import SwiftUI

enum Palette {
    static let ink = Color(red: 0.12, green: 0.13, blue: 0.27)
    static let indigo = Color(red: 0.31, green: 0.25, blue: 0.55)
    static let teal = Color(red: 0.05, green: 0.58, blue: 0.61)
    static let amber = Color(red: 0.75, green: 0.43, blue: 0.10)
    static let paper = Color(red: 0.985, green: 0.977, blue: 0.957)
}

struct RuntimeLogo: View {
    let runtime: ServiceRuntime
    let command: String

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(backgroundColor.opacity(0.12))
            switch runtime {
            case .node:
                Image(systemName: "hexagon.fill")
                    .font(.system(size: 18))
                    .overlay {
                        Text("N")
                            .font(.system(size: 10, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                    }
            case .java:
                Image(systemName: "cup.and.saucer.fill")
                    .font(.system(size: 17, weight: .semibold))
            case .redis:
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 17, weight: .semibold))
            case .other:
                Image(systemName: "terminal.fill")
                    .font(.system(size: 16, weight: .semibold))
            }
        }
        .foregroundStyle(backgroundColor)
        .frame(width: 25, height: 25)
        .help("\(runtime.displayName) · \(command)")
        .accessibilityLabel("\(runtime.displayName)，进程 \(command)")
    }

    private var backgroundColor: Color {
        switch runtime {
        case .node: Color(red: 0.25, green: 0.55, blue: 0.22)
        case .java: Color(red: 0.80, green: 0.32, blue: 0.12)
        case .redis: Color(red: 0.78, green: 0.19, blue: 0.20)
        case .other: Palette.indigo
        }
    }
}

struct ActionIconButton: View {
    let title: String
    let symbol: String
    var tint: Color = Palette.indigo
    var tip: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(tint)
        .hoverTip(tip ?? title)
        .accessibilityLabel(title)
    }
}

private struct SearchFieldFrameReader: NSViewRepresentable {
    let onChange: (CGRect, Int) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) {
        view.onChange = onChange
        DispatchQueue.main.async { view.reportFrame() }
    }

    final class TrackingView: NSView {
        var onChange: ((CGRect, Int) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { self.reportFrame() }
        }

        override func layout() {
            super.layout()
            reportFrame()
        }

        func reportFrame() {
            guard let window else { return }
            onChange?(convert(bounds, to: nil), window.windowNumber)
        }
    }
}

struct DashboardView: View {
    @EnvironmentObject private var store: MonitorStore
    @State private var search = ""
    @State private var searchFrame: CGRect = .zero
    @State private var searchWindowNumber: Int?
    @FocusState private var searchFocused: Bool
    @State private var clickMonitor: Any?
    @State private var collapsedGroups: Set<ServiceGroup> = []
    @State private var favoritesOnly = false
    @State private var pendingRemoval: ServiceFavorite?
    @State private var pendingStop: StopRequest?

    private enum StopRequest {
        case service(MonitoredService)
        case group(ServiceGroup, [MonitoredService])

        var services: [MonitoredService] {
            switch self {
            case .service(let service): [service]
            case .group(_, let services): services
            }
        }

        var actionTitle: String {
            switch self {
            case .service: "停止服务"
            case .group(let group, _): group.isBranch ? "关闭分支服务" : "关闭目录服务"
            }
        }

        var detail: String {
            switch self {
            case .service(let service):
                let status = service.isListening ? "端口 \(service.ports.map(String.init).joined(separator: ", "))" : "未监听端口"
                return "\(service.repositoryName) · PID \(service.pid) · \(status)。操作前会重新核对进程身份。"
            case .group(let group, let services):
                let names = services.map { "\($0.repositoryName) · PID \($0.pid)\($0.isListening ? ":\($0.ports.map(String.init).joined(separator: ","))" : "（未监听）")" }
                let scope = group.isBranch ? "分支" : "目录"
                return "\(scope) \(group.title) 的 \(services.count) 个服务：\(names.joined(separator: "、"))。将逐个核对进程身份后停止。"
            }
        }
    }

    private var stopped: [ServiceFavorite] {
        store.stoppedFavorites.filter { $0.matches(search: search) }
    }

    private var sections: [ServiceGroup] {
        Set(store.groups + stopped.map(\.group)).sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.sortKey < $1.sortKey : order == .orderedAscending
        }
    }

    private func rows(_ group: ServiceGroup) -> [MonitoredService] {
        store.services(in: group, matching: search).filter { !favoritesOnly || store.favorite(for: $0) != nil }
    }

    private var visibleCount: Int {
        sections.reduce(stopped.count) { $0 + rows($1).count }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if store.visibleServices.isEmpty && store.stoppedFavorites.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        ForEach(sections, id: \.self) { group in
                            let items = rows(group)
                            let saved = stopped.filter { $0.group == group }
                            if !items.isEmpty || !saved.isEmpty {
                                groupSection(group, items: items, saved: saved)
                            }
                        }
                        if visibleCount == 0 {
                            if favoritesOnly && search.isEmpty {
                                ContentUnavailableView("当前范围没有收藏", systemImage: "star")
                            } else {
                                ContentUnavailableView.search(text: search)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    }
                    .padding(26)
                }
            }
            Divider()
            footer
        }
        .background(Palette.paper)
        .defaultFocus($searchFocused, false)
        .focusedSceneValue(\.focusSearchField, { searchFocused = true })
        .focusedSceneValue(\.toggleFavorites, store.favorites.isEmpty ? nil : { favoritesOnly.toggle() })
        .onChange(of: store.favorites.isEmpty) { if store.favorites.isEmpty { favoritesOnly = false } }
        .sheet(item: $store.draft) { FavoriteSetup(draft: $0).environmentObject(store) }
        .alert("取消收藏启动方式？", isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        )) {
            Button("取消收藏", role: .destructive) {
                if let item = pendingRemoval { store.remove(item) }
                pendingRemoval = nil
            }
            Button("保留", role: .cancel) { pendingRemoval = nil }
        } message: {
            if let item = pendingRemoval {
                Text("\(item.name) · \(item.group.title)\n只移除收藏，保留项目文件和连接许可。")
            }
        }
        .task { store.startPolling() }
        .onAppear {
            DispatchQueue.main.async { clearSearchFocus() }
            guard clickMonitor == nil else { return }
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
                guard event.windowNumber == searchWindowNumber else { return event }
                guard !searchFrame.contains(event.locationInWindow) else { return event }
                DispatchQueue.main.async { clearSearchFocus() }
                return event
            }
        }
        .onDisappear {
            if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
            clickMonitor = nil
        }
        .alert("停止本地服务？", isPresented: Binding(
            get: { pendingStop != nil },
            set: { if !$0 { pendingStop = nil } }
        )) {
            Button(pendingStop?.actionTitle ?? "停止服务", role: .destructive) {
                guard let request = pendingStop else { return }
                pendingStop = nil
                Task { await store.stop(request.services) }
            }
            Button("取消", role: .cancel) { pendingStop = nil }
        } message: {
            if let request = pendingStop {
                Text(request.detail)
            }
        }
        .alert("Komo", isPresented: Binding(
            get: { store.message != nil },
            set: { if !$0 { store.message = nil } }
        )) {
            Button("知道了") { store.message = nil }
        } message: {
            Text(store.message ?? "")
        }
    }

    private func clearSearchFocus() {
        searchFocused = false
        if let searchWindowNumber {
            NSApp.window(withWindowNumber: searchWindowNumber)?.makeFirstResponder(nil)
        }
    }

    private var header: some View {
        HStack {
            Spacer()
            if !store.favorites.isEmpty {
                Button { favoritesOnly.toggle() } label: {
                    Image(systemName: favoritesOnly ? "star.fill" : "star")
                        .foregroundStyle(favoritesOnly ? Palette.amber : Color.secondary)
                        .frame(width: 22, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverTip(favoritesOnly ? "显示全部服务 ⇧⌘F" : "只看收藏 ⇧⌘F")
                .accessibilityLabel(favoritesOnly ? "显示全部服务" : "只看收藏")
            }
            TextField("搜索分支、目录或端口", text: $search)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 220)
                .overlay(alignment: .trailing) {
                    if !search.isEmpty {
                        Button {
                            search = ""
                            searchFocused = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                        .hoverTip("清除搜索")
                        .padding(.trailing, 6)
                    }
                }
                .focused($searchFocused)
                .onExitCommand { clearSearchFocus() }
                .background(SearchFieldFrameReader { frame, windowNumber in
                    if searchFrame != frame { searchFrame = frame }
                    if searchWindowNumber != windowNumber { searchWindowNumber = windowNumber }
                })
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 7)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "eye")
                .font(.system(size: 43, weight: .light))
                .foregroundStyle(Palette.indigo)
            Text("当前没有需要显示的本地服务")
                .font(.title3.weight(.semibold))
            Text("默认显示主目录下开发 worktree 的服务；可选择其他目录，或恢复已隐藏的服务。")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if store.rootFilter != nil {
                Button("查看全部 Git 工作区") { store.clearRoot() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }

    private func groupSection(_ group: ServiceGroup, items: [MonitoredService], saved: [ServiceFavorite]) -> some View {
        let collapsed = collapsedGroups.contains(group)
        let scope = group.isBranch ? "分支" : "目录"
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    if collapsed {
                        collapsedGroups.remove(group)
                    } else {
                        collapsedGroups.insert(group)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                            .font(.caption.weight(.bold))
                        Image(systemName: group.isBranch ? "point.3.connected.trianglepath.dotted" : "folder")
                        Text(group.title)
                            .font(.system(.title3, design: .rounded, weight: .semibold))
                            .foregroundStyle(Palette.ink)
                        Text("\(items.count + saved.count)")
                            .font(.caption.weight(.bold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Palette.indigo.opacity(0.09), in: Capsule())
                    }
                    .foregroundStyle(Palette.indigo)
                }
                .buttonStyle(.plain)
                .help("\(collapsed ? "展开" : "折叠")\(scope) \(group.title)\(group.isBranch ? "" : "；此目录当前未检出分支")")
                Spacer()
                if !items.isEmpty {
                    ActionIconButton(title: "关闭\(scope) \(group.title) 的 \(items.count) 个服务", symbol: "power", tint: .red) {
                        pendingStop = .group(group, items)
                    }
                    .disabled(store.isStopping)
                }
            }
            if !collapsed {
                ForEach(items) { service in
                    serviceCard(service)
                }
                ForEach(saved) { item in
                    StoppedFavoriteRow(item: item) { pendingRemoval = item }
                }
            }
        }
    }

    private func serviceCard(_ service: MonitoredService) -> some View {
        let statusColor = service.isListening ? Palette.teal : Palette.amber
        let hasListeningPeer = !service.isListening && store.services.contains {
            $0.pid != service.pid && $0.isListening && $0.worktree == service.worktree &&
            $0.javaIdentity?.jarPath == service.javaIdentity?.jarPath && service.javaIdentity != nil
        }
        return HStack(alignment: .center, spacing: 18) {
            RoundedRectangle(cornerRadius: 6)
                .fill(statusColor)
                .frame(width: 6, height: 56)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(service.repositoryName)
                        .font(.headline)
                        .foregroundStyle(Palette.ink)
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                        .help(service.isListening ? "监听中" : "未监听端口")
                        .accessibilityLabel(service.isListening ? "监听中" : "未监听端口")
                    let favorite = store.favorite(for: service)
                    if store.capturing.contains(service.pid) {
                        ProgressView().controlSize(.mini).frame(width: 22, height: 22)
                    } else {
                        FavoriteStar(selected: favorite != nil, name: service.repositoryName) {
                            if let favorite { store.remove(favorite) }
                            else { Task { await store.capture(service) } }
                        }
                        .disabled(favorite.map { store.starting.contains($0.id) } == true)
                    }
                    if hasListeningPeer {
                        Image(systemName: "square.on.square")
                            .font(.caption)
                            .foregroundStyle(Palette.amber)
                            .help("同一目录和 JAR 还有一个正在监听的 Java 进程；请核对后手动停止")
                            .accessibilityLabel("疑似重复进程")
                    }
                }
                HStack(spacing: 6) {
                    Text(service.worktree)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(service.worktree, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .hoverTip("复制完整目录")
                    .accessibilityLabel("复制 \(service.repositoryName) 目录")
                }
                HStack(spacing: 7) {
                    RuntimeLogo(runtime: service.runtime, command: service.command)
                    Text(service.isListening ? "PID \(service.pid) · \(service.addresses.joined(separator: ", "))" : "PID \(service.pid) · 未监听端口")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 10)
            HStack(spacing: 5) {
                ForEach(service.ports, id: \.self) { port in
                    Text(String(port))
                        .font(.system(.subheadline, design: .monospaced, weight: .semibold))
                        .foregroundStyle(Palette.indigo)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(Palette.indigo.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            if let url = service.localURL {
                ActionIconButton(title: "打开 \(url.absoluteString)", symbol: "arrow.up.right.square") {
                    NSWorkspace.shared.open(url)
                }
            }
            ActionIconButton(title: "停止 \(service.repositoryName) · PID \(service.pid)", symbol: "stop.fill", tint: .red) {
                pendingStop = .service(service)
            }
                .disabled(store.isStopping)
            ActionIconButton(title: "隐藏 \(service.repositoryName)", symbol: "eye.slash", tint: .gray) {
                store.hide(service)
            }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 15)
        .background(.white, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.ink.opacity(0.07)))
    }

    private var footer: some View {
        HStack {
            Label("\(store.visibleServices.count) 个服务 · \(store.groups.count) 组", systemImage: "circle.fill")
                .font(.caption)
                .foregroundStyle(Palette.teal)
            if !store.stoppedFavorites.isEmpty {
                Label("\(store.stoppedFavorites.count) 个已停止", systemImage: "star.fill")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !store.hiddenServices.isEmpty {
                ActionIconButton(title: "恢复隐藏的服务", symbol: "eye") { store.restoreHidden() }
            }
            if let root = store.rootFilter {
                Label(URL(fileURLWithPath: root).lastPathComponent, systemImage: "folder.fill")
                    .lineLimit(1)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("当前工作区：\(root)")
                ActionIconButton(title: "清除工作区过滤", symbol: "line.3.horizontal.decrease.circle") {
                    store.clearRoot()
                }
            }
            ActionIconButton(title: "选择工作区", symbol: "folder") { store.chooseRoot() }
            if let date = store.lastUpdated {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 14))
                    .foregroundStyle(.tertiary)
                    .help("更新于 \(date.formatted(date: .omitted, time: .standard))")
                    .accessibilityLabel("更新于 \(date.formatted(date: .omitted, time: .standard))")
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 11)
    }
}

struct MenuPanelView: View {
    @EnvironmentObject private var store: MonitorStore
    @Environment(\.openWindow) private var openWindow
    @Binding var module: MonitorModule
    let mainWindow: WindowReference
    @State private var panel = WindowReference()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Komo").font(.headline)
                Spacer()
                Text("\(store.visibleServices.count) 个服务")
                    .foregroundStyle(.secondary)
            }
            ForEach(store.groups.prefix(6), id: \.self) { group in
                HStack {
                    Image(systemName: group.isBranch ? "point.3.connected.trianglepath.dotted" : "folder")
                        .foregroundStyle(Palette.indigo)
                    Text(group.title).lineLimit(1)
                    Spacer()
                    Text("\(store.services(in: group, matching: "").count)")
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
            }
            Divider()
            HStack {
                moduleButton(.services)
                moduleButton(.permissions)
                ActionIconButton(title: "立即刷新服务", symbol: "arrow.clockwise") {
                    Task { await store.refresh() }
                }
            }
        }
        .padding(16)
        .frame(width: 260)
        .background(WindowAnchor(reference: panel))
        .task { store.startPolling() }
    }

    private func moduleButton(_ destination: MonitorModule) -> some View {
        Button(destination.title, systemImage: destination.symbol) {
            module = destination
            panel.window?.orderOut(nil)
            if NSApp.isHidden { NSApp.unhide(nil) }
            NSApp.activate()
            openWindow(id: "main")
            // Let SwiftUI finish dismissing the menu and opening the scene first.
            DispatchQueue.main.async { mainWindow.bringForward() }
        }
        .controlSize(.small)
    }
}
