import AppKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

enum ConnectionVisualStatus: Equatable {
    case active, paused(PermitPauseScope), missingCredential, ungranted
    case grantsPaused, partiallyPaused

    func connectionBadge(for enabled: [PermitGrant]) -> Self {
        guard !enabled.isEmpty, enabled.allSatisfy(\.isPaused) else { return self }
        if case .paused = self { return self }
        return .grantsPaused
    }

    func capabilityBadge(for grants: [PermitGrant]) -> Self {
        if case .paused = self { return self }
        guard grants.contains(where: \.isPaused) else { return self }
        if grants.allSatisfy(\.isPaused) { return .grantsPaused }
        return .partiallyPaused
    }

    var label: String {
        switch self {
        case .active: "许可有效"
        case .grantsPaused: "授权已暂停"
        case .partiallyPaused: "部分授权已暂停"
        case .paused(.all): "全局已暂停"
        case .paused(.group): "分组已暂停"
        case .paused(.connection): "连接已暂停"
        case .missingCredential: "凭据待登记"
        case .ungranted: "未授权"
        }
    }

    var symbol: String {
        switch self {
        case .active: "checkmark"
        case .paused, .grantsPaused, .partiallyPaused: "pause.fill"
        case .missingCredential: "key.fill"
        case .ungranted: "minus"
        }
    }

    var color: Color {
        switch self {
        case .active: Color(red: 0.08, green: 0.48, blue: 0.34)
        case .paused, .grantsPaused: Color(red: 0.69, green: 0.18, blue: 0.28)
        case .missingCredential, .partiallyPaused: Palette.amber
        case .ungranted: Color(red: 0.46, green: 0.49, blue: 0.55)
        }
    }

    var needsCapabilityMarker: Bool {
        switch self {
        case .paused, .grantsPaused, .partiallyPaused, .missingCredential: true
        case .active, .ungranted: false
        }
    }
}

private struct ConnectionTypeIcon: View {
    let kind: ConnectionKind
    let status: ConnectionVisualStatus

    private var color: Color {
        switch kind {
        case .postgresql: Color(red: 0.20, green: 0.40, blue: 0.63)
        case .sqlServer: Color(red: 0.64, green: 0.20, blue: 0.28)
        case .mysql: Color(red: 0.0, green: 0.48, blue: 0.58)
        case .redis: Color(red: 0.82, green: 0.18, blue: 0.18)
        }
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9).fill(color.opacity(0.1))
            switch kind {
            case .postgresql:
                PostgreSQLElephant()
                    .stroke(color, style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round))
                    .frame(width: 24, height: 24)
            case .sqlServer:
                Image(systemName: "server.rack").font(.system(size: 19, weight: .semibold))
            case .mysql:
                Image(systemName: "fish").font(.system(size: 19, weight: .semibold))
            case .redis:
                Image(systemName: "square.3.layers.3d").font(.system(size: 20, weight: .bold))
            }
        }
        .foregroundStyle(color)
        .frame(width: 38, height: 38)
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: status.symbol)
                .font(.system(size: 7, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 14, height: 14)
                .background(status.color, in: Circle())
                .overlay(Circle().strokeBorder(.white, lineWidth: 1))
                .offset(x: 3, y: 3)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(kind.label)，\(status.label)")
        .help("\(kind.label) · \(status.label)")
    }
}

private struct PostgreSQLElephant: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        // Draw the ears and trunk in a square, then scale to the icon bounds.
        path.move(to: CGPoint(x: 8, y: 8))
        path.addCurve(to: CGPoint(x: 3, y: 15),
                      control1: CGPoint(x: 2, y: 3), control2: CGPoint(x: 0.5, y: 10))
        path.addQuadCurve(to: CGPoint(x: 7.5, y: 16), control: CGPoint(x: 5, y: 18))
        path.move(to: CGPoint(x: 16, y: 8))
        path.addCurve(to: CGPoint(x: 21, y: 15),
                      control1: CGPoint(x: 22, y: 3), control2: CGPoint(x: 23.5, y: 10))
        path.addQuadCurve(to: CGPoint(x: 17, y: 16), control: CGPoint(x: 19, y: 17))
        path.move(to: CGPoint(x: 9.5, y: 15.5))
        path.addCurve(to: CGPoint(x: 8.5, y: 6.5),
                      control1: CGPoint(x: 6.5, y: 13), control2: CGPoint(x: 6.5, y: 8.5))
        path.addQuadCurve(to: CGPoint(x: 16, y: 6.5), control: CGPoint(x: 12, y: 3))
        path.addCurve(to: CGPoint(x: 15, y: 14.5),
                      control1: CGPoint(x: 18, y: 8.5), control2: CGPoint(x: 17.5, y: 12))
        path.addQuadCurve(to: CGPoint(x: 15, y: 18.5), control: CGPoint(x: 15, y: 17))
        path.addQuadCurve(to: CGPoint(x: 10, y: 20), control: CGPoint(x: 13.5, y: 23))
        path.move(to: CGPoint(x: 9.8, y: 10.7))
        path.addLine(to: CGPoint(x: 10.2, y: 10.7))
        path.move(to: CGPoint(x: 14, y: 10.7))
        path.addLine(to: CGPoint(x: 14.4, y: 10.7))
        return path.applying(CGAffineTransform(scaleX: rect.width / 24, y: rect.height / 24))
            .offsetBy(dx: rect.minX, dy: rect.minY)
    }
}

private struct ConnectionCardDrag: Codable, Equatable, Transferable {
    let connectionID: UUID
    let sessionID: UUID

    private static let contentType = UTType(exportedAs: "com.kelvin.kmonitor.connection-card-order",
                                            conformingTo: .data)

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: contentType) { data in
            try JSONDecoder().decode(Self.self, from: data)
        }
    }

    func makeProvider() -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: Self.contentType.identifier,
                                            visibility: .ownProcess) { completion in
            do { completion(try JSONEncoder().encode(self), nil) }
            catch { completion(nil, error) }
            return nil
        }
        return provider
    }
}

private struct AuthorizationGuide: View {
    @Environment(\.dismiss) private var dismiss
    private let terms = [
        ("连接", "在 Komo 登记一次，Agent 只需指定连接代号。"),
        ("直接授权", "盾牌入口。Komo 分别核验读、写、DDL 许可并执行操作。默认口令 check。"),
        ("程序授权", "仅用于关系型数据库，每次启动核验许可。Redis 由项目自管。默认口令 program。"),
        ("许可", "授权产生的记录。读、写、DDL 和程序运行互不替代。"),
        ("口令", "用于匹配许可的用途标识，与数据库密码分开。"),
        ("预检", "只检查目标、许可和凭据登记，不取密码、不试连，也不启动程序。"),
        ("启动确认", "项目目录默认仅首次确认。含子目录及新增、修改的脚本或 JAR，每次仍验权。")
    ]

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("授权说明").font(.title2.bold())
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            ScrollView {
                HStack(alignment: .top, spacing: 20) {
                    VStack(spacing: 10) {
                        Text("程序授权流程").font(.headline)
                        if let diagram = NSImage(named: "ProgramAuthorization") {
                            Image(nsImage: diagram).resizable().scaledToFit()
                                .accessibilityLabel("每次启动都由 Komo 验权，首次确认后再复核。未通过则不启动。")
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                    .frame(width: 330)
                    VStack(alignment: .leading, spacing: 12) {
                        Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 9) {
                            GridRow { Text("术语"); Text("含义") }.font(.headline)
                            ForEach(terms, id: \.0) { term in
                                Divider()
                                GridRow {
                                    Text(term.0).fontWeight(.medium).fixedSize()
                                    Text(term.1).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        Divider()
                        Label("何时重新确认", systemImage: "hand.raised").font(.headline)
                        Text("Python、Node 和 Ruby 项目可按目录信任。更换目录、运行时、数据源或授权范围需重新确认。其他程序按原命令确认。可在连接卡片的「程序授权」中重置启动确认。")
                        Text("暂停、过期或收回许可会阻止后续启动。已启动的程序仍可按账号权限运行。")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 6)
                .padding(.trailing, 12)
            }
        }
        .padding(20)
        .frame(width: 800, height: 565)
    }
}

struct ConnectionPermitView: View {
    @State private var registry = PermitRegistry()
    @State private var search = ""
    @State private var collapsedGroups: Set<PermitGroup> = []
    @State private var expandedConnections: Set<UUID> = []
    @State private var verifiedPinID: UUID?
    @State private var selectedCapabilities: [UUID: PermitCapability] = [:]
    @State private var editor: Editor?
    @State private var testingGrant: UUID?
    @State private var probeMessage: String?
    @State private var showDiagnostics = false
    @State private var showAuthorizationGuide = false
    @State private var pendingDelete: PermitConnection?
    @State private var pendingRevoke: RevokeRequest?
    @State private var pendingForget: (grantID: UUID, project: TrustedProject)?
    @State private var errorMessage: String?
    @State private var canEdit = false
    @State private var cardDrag: ConnectionCardDrag?
    @State private var dropTarget: UUID?

    private let file = PermitFile.local

    private struct GrantEdit {
        let connection: PermitConnection
        var original: PermitGrant?
        var initialOperation: PermitOperation = .read
    }

    private enum Editor: Identifiable {
        case connection(PermitConnection)
        case grant(GrantEdit)

        var id: String {
            switch self {
            case .connection(let connection): "connection-\(connection.id)"
            case .grant(let edit): "grant-\(edit.original?.id ?? edit.connection.id)-\(edit.initialOperation.rawValue)"
            }
        }
    }

    private struct RevokeRequest {
        let connection: PermitConnection
        let grants: [PermitGrant]
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .background(Palette.paper)
        .task { load() }
        .onReceive(NotificationCenter.default.publisher(for: PermitFile.trustChanged)
            .receive(on: DispatchQueue.main)) { notice in
            if let update = notice.object as? ProgramTrustUpdate, update.directory == file.directory {
                update.apply(to: &registry)
            }
        }
        .sheet(item: $editor) { item in
            switch item {
            case .connection(let connection):
                ConnectionPermitEditor(connection: connection, errorMessage: $errorMessage, onSave: saveConnection)
            case .grant(let edit):
                ConnectionGrantEditor(connection: edit.connection, original: edit.original,
                                      initialOperation: edit.initialOperation,
                                      errorMessage: $errorMessage) { grant in
                    saveGrant(grant, edit: edit)
                }
            }
        }
        .sheet(isPresented: $showAuthorizationGuide) { AuthorizationGuide() }
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticLogView()
        }
        .alert("测试连接", isPresented: Binding(
            get: { probeMessage != nil },
            set: { if !$0 { probeMessage = nil } }
        )) {
            Button("知道了") { probeMessage = nil }
        } message: {
            Text(probeMessage ?? "")
        }
        .alert("删除数据库连接？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { connection in
            Button("取消", role: .cancel) {}
            Button("删除连接", role: .destructive) { deleteConnection(connection) }
        } message: { connection in
            Text("将从本机移除「\(cardHeading(connection))」、全部关联授权和历史，以及该连接独用的钥匙串凭据。此操作无法撤销，不会删除数据库中的数据。")
        }
        .alert("取消此项目的信任？", isPresented: Binding(
            get: { pendingForget != nil },
            set: { if !$0 { pendingForget = nil } }
        ), presenting: pendingForget) { item in
            Button("取消信任", role: .destructive) {
                do { registry = try file.forgetProject(item.project, grantID: item.grantID) }
                catch {
                    load()
                    errorMessage = "无法取消信任，请核对最新的项目授权详情。"
                }
            }
            Button("保留信任", role: .cancel) {}
        } message: { item in
            Text("\(item.project.directory)\n\(item.project.javaEntry ?? "")\n清除此范围的已知启动确认，包括同一次确认关联的其他数据源。下次启动需重新确认。保留连接许可、其他项目和运行中的进程。")
        }
        .alert("收回权限？", isPresented: Binding(
            get: { pendingRevoke != nil },
            set: { if !$0 { pendingRevoke = nil } }
        ), presenting: pendingRevoke) { request in
            Button("收回权限", role: .destructive) { revoke(request) }
            Button("取消", role: .cancel) {}
        } message: { request in
            Text("收回 \(request.connection.alias) 的 \(request.grants.count) 项授权。需要再次授权才能恢复访问。")
        }
        .alert("连接许可", isPresented: Binding(
            get: { editor == nil && errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("知道了") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(ConnectionKind.allCases) { kind in
                    Button(kind.label) { editor = .connection(PermitConnection(target: kind.newTarget)) }
                }
            } label: {
                Label("新增连接", systemImage: "plus")
            }
            .disabled(!canEdit)
            Spacer()
            TextField("搜索连接、数据库或类型", text: $search)
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
            Button("授权说明", systemImage: "questionmark.circle") { showAuthorizationGuide = true }
                .help("查看程序授权流程和术语表")
            Button("诊断日志", systemImage: "list.bullet.rectangle") { showDiagnostics = true }
                .help("查看本机数据库操作与拒绝原因")
            Button(registry.allPaused ? "取消全局暂停" : "暂停全部许可",
                   systemImage: registry.allPaused ? "play.fill" : "pause.fill") {
                updateRegistry { $0.setAllPaused(!$0.allPaused) }
            }
            .tint(registry.allPaused ? Palette.indigo : .red)
            .help("应用于全部数据库，保留每项授权及其有效期")
            .disabled(!canEdit)
        }
        .controlSize(.small)
        .padding(.horizontal, 26)
        .padding(.vertical, 7)
    }

    @ViewBuilder
    private var content: some View {
        if !canEdit {
            ContentUnavailableView("许可记录不可用", systemImage: "exclamationmark.lock",
                                   description: Text("恢复本地记录后可重新打开此窗口。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if registry.connections.isEmpty {
            ContentUnavailableView("尚无连接", systemImage: "lock.shield",
                                   description: Text("点「新增连接」登记数据库。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
            let visible = PermitGroup.allCases.flatMap { registry.orderedConnections(in: $0) }.filter { connection in
                query.isEmpty || [connection.alias, connection.displayTitle, connection.target.resource,
                                  connection.target.kind.label, connection.group.title]
                    .contains { $0.localizedCaseInsensitiveContains(query) }
            }

            if visible.isEmpty {
                ContentUnavailableView.search(text: query)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TimelineView(.periodic(from: .now, by: 5)) { context in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 24) {
                            ForEach(PermitGroup.allCases) { group in
                                let connections = visible.filter { $0.group == group }
                                if !connections.isEmpty {
                                    groupSection(group, connections: connections, now: context.date)
                                }
                            }
                        }
                        .padding(26)
                    }
                }
            }
        }
    }

    private func groupSection(_ group: PermitGroup, connections: [PermitConnection], now: Date) -> some View {
        let collapsed = collapsedGroups.contains(group)
        let paused = registry.isPaused(group)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    if collapsed { collapsedGroups.remove(group) } else { collapsedGroups.insert(group) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                            .font(.caption.weight(.bold))
                        Image(systemName: group == .redis ? "square.3.layers.3d" : "cylinder")
                        Text(group.title)
                            .font(.system(.title3, design: .rounded, weight: .semibold))
                            .foregroundStyle(Palette.ink)
                        Text("\(connections.count)")
                            .font(.caption.weight(.bold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Palette.indigo.opacity(0.09), in: Capsule())
                    }
                    .foregroundStyle(Palette.indigo)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(collapsed ? "展开" : "折叠")\(group.title)分组")
                if paused {
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(Palette.indigo)
                        .help("分组已暂停")
                        .accessibilityLabel("分组已暂停")
                }
                Spacer()
                ActionIconButton(title: paused ? "取消\(group.title)分组暂停" : "暂停全部\(group.title)许可",
                                 symbol: paused ? "play.fill" : "power", tint: paused ? Palette.indigo : .red) {
                    updateRegistry { $0.setPaused(!paused, for: group) }
                }
            }
            if !collapsed {
                ForEach(connections) { connection in
                    reorderableCard(connection, now: now, canDrag: connections.count > 1)
                }
            }
        }
    }

    private func reorderableCard(_ connection: PermitConnection, now: Date, canDrag: Bool) -> some View {
        let edge = dropTarget == connection.id ? insertionEdge(for: connection) : nil
        return connectionCard(connection, now: now, canDrag: canDrag)
            .overlay(alignment: edge == .top ? .top : .bottom) {
                if let edge {
                    Capsule()
                        .fill(Palette.indigo)
                        .frame(height: 3)
                        .padding(.horizontal, 3)
                        .offset(y: edge == .top ? -6 : 6)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .dropDestination(for: ConnectionCardDrag.self) { items, _ in
                guard items.count == 1, let item = items.first, item == cardDrag else { return false }
                defer {
                    cardDrag = nil
                    dropTarget = nil
                }
                var updated = registry
                return updated.moveConnection(item.connectionID, to: connection.id) && persist(updated)
            } isTargeted: { isTargeted in
                if isTargeted, insertionEdge(for: connection) != nil {
                    dropTarget = connection.id
                } else if dropTarget == connection.id {
                    dropTarget = nil
                }
            }
    }

    private func insertionEdge(for connection: PermitConnection) -> VerticalEdge? {
        let ordered = registry.orderedConnections(in: connection.group)
        guard let id = cardDrag?.connectionID, id != connection.id,
              let source = ordered.firstIndex(where: { $0.id == id }),
              let target = ordered.firstIndex(where: { $0.id == connection.id }) else { return nil }
        return source < target ? .bottom : .top
    }

    private func dragHandle(for connection: PermitConnection) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 22, height: 24)
            .contentShape(Rectangle())
            .onDrag {
                let drag = ConnectionCardDrag(connectionID: connection.id, sessionID: UUID())
                cardDrag = drag
                dropTarget = nil
                return drag.makeProvider()
            } preview: {
                Text(cardHeading(connection))
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.white, in: RoundedRectangle(cornerRadius: 8))
            }
            .hoverTip("拖动调整组内顺序")
            .accessibilityLabel("\(cardHeading(connection)) 排序手柄")
    }

    private func connectionCard(_ connection: PermitConnection, now: Date, canDrag: Bool) -> some View {
        let expanded = expandedConnections.contains(connection.id)
        let hasCredential = connection.credentialID.map(PermitKeychain.exists) ?? false
        let grants = registry.grants.filter { $0.connectionID == connection.id }.sorted { $0.grantedAt > $1.grantedAt }
        let current = grants.filter { $0.isCurrent(for: connection, at: now) }
        let enabled = current.filter { connection.isEnabled($0.capability) }
        let grouped = Dictionary(grouping: enabled, by: \.capability)
        let capabilities = grouped.keys.sorted(by: capabilityOrder)
        let history = grants.filter { !$0.isCurrent(for: connection, at: now) || !connection.isEnabled($0.capability) }
        let status = cardStatus(connection, capabilities: capabilities, hasCredential: hasCredential)

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 11) {
                ConnectionTypeIcon(kind: connection.target.kind, status: status.connectionBadge(for: enabled))
                VStack(alignment: .leading, spacing: 5) {
                    Button {
                        if expanded { expandedConnections.remove(connection.id) }
                        else { expandedConnections.insert(connection.id) }
                    } label: {
                        titleLabel(connection, expanded: expanded)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(expanded ? "收起连接详情" : "展开连接详情")
                    .accessibilityLabel(cardHeading(connection))
                    .accessibilityValue(expanded ? "已展开" : "已收起")
                    primaryMetadata(connection)
                        .font(.caption.monospaced())
                }
                Spacer(minLength: 4)
                cardActions(connection, hasCredential: hasCredential)
                if canDrag { dragHandle(for: connection) }
            }

            if !capabilities.isEmpty {
                capabilityList(capabilities, connection: connection, status: status, grants: grouped)
                    .padding(.leading, 49)
                if let selection = selectedCapabilities[connection.id], let grants = grouped[selection] {
                    capabilityDetails(selection, connection: connection, grants: grants)
                        .padding(.leading, 49)
                }
            }

            if expanded {
                Divider()
                if verifiedPinID == connection.id, connection.serverCertificate != nil {
                    Label("服务器证书已保存并回读确认", systemImage: "checkmark.shield.fill")
                        .font(.caption).foregroundStyle(.green)
                }
                connectionDetail(connection, current: current, history: history, now: now, hasCredential: hasCredential)
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 11)
        .background(.white, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.ink.opacity(0.08)).allowsHitTesting(false)
        }
    }

    private func cardStatus(_ connection: PermitConnection, capabilities: [PermitCapability],
                            hasCredential: Bool) -> ConnectionVisualStatus {
        if let pause = registry.pauseScope(for: connection) { return .paused(pause) }
        if !hasCredential { return .missingCredential }
        return capabilities.isEmpty ? .ungranted : .active
    }

    private func titleLabel(_ connection: PermitConnection, expanded: Bool) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 0) {
                Text(connection.displayTitle)
                    .font(.headline)
                    .foregroundStyle(Palette.ink)
                    .layoutPriority(1)
                if connection.displayTitle != connection.alias {
                    Text("（\(connection.alias)）")
                        .font(.subheadline.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
    }

    private func cardHeading(_ connection: PermitConnection) -> String {
        let description = connection.displayTitle
        return description == connection.alias ? connection.alias : "\(description)（\(connection.alias)）"
    }

    private func primaryMetadata(_ connection: PermitConnection) -> some View {
        let resource = connection.target.resource
        let description = resource.isEmpty ? "数据库待登记" : "数据库 \(resource)"
        return HStack(spacing: 9) {
            accountLine(connection)
            Label {
                Text(resource.isEmpty ? "—" : resource)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                Image(systemName: "cylinder")
            }
            .foregroundStyle(resource.isEmpty ? Color.secondary : Palette.ink)
            .help(description)
            .accessibilityLabel(description)
        }
    }

    private func accountLine(_ connection: PermitConnection) -> some View {
        let account = connection.target.account
        let historical = connection.importedAuthorization?.fields.first { $0.label == "历史账号" }?.value
        let isHistorical = account.isEmpty && historical != nil
        let value = account.isEmpty ? historical ?? "—" : account
        let description = isHistorical ? "历史账号：\(value)" : account.isEmpty ? "账号待登记" : "账号：\(value)"
        return Label {
            Text(isHistorical ? "\(value)（历史）" : value).lineLimit(1)
        } icon: {
            Image(systemName: isHistorical ? "clock.arrow.circlepath" : "person.crop.circle")
        }
        .foregroundStyle(isHistorical || account.isEmpty ? Color.secondary : Palette.ink)
        .help(description)
        .accessibilityLabel(description)
    }

    private func cardActions(_ connection: PermitConnection, hasCredential: Bool) -> some View {
        HStack(spacing: 8) {
            let needsCredential = !hasCredential
            ActionIconButton(title: "编辑连接和凭据",
                             symbol: needsCredential ? "key" : "pencil",
                             tint: needsCredential ? Palette.amber : Palette.indigo) {
                verifiedPinID = nil
                editor = .connection(connection)
            }
            ActionIconButton(title: "直接授权", symbol: "checkmark.shield",
                             tip: connection.canAuthorize ? nil : "补全连接资料后可授权") {
                editor = .grant(GrantEdit(connection: connection))
            }
            .disabled(!connection.canAuthorize)
            if connection.target.kind.operations.contains(.program) {
                ActionIconButton(title: "程序授权", symbol: "play.rectangle",
                                 tip: connection.canAuthorize ? "程序授权 · 首次启动确认，每次核验许可" : "补全连接资料后可授权") {
                    editor = .grant(GrantEdit(connection: connection, initialOperation: .program))
                }
                .disabled(!connection.canAuthorize)
            }
            ActionIconButton(title: connection.paused ? "取消连接暂停" : "暂停连接",
                             symbol: connection.paused ? "play.fill" : "pause.fill") {
                updateRegistry { registry in
                    if let index = registry.connections.firstIndex(where: { $0.id == connection.id }) {
                        registry.connections[index].paused.toggle()
                    }
                }
            }
        }
        .controlSize(.small)
    }

    private func capabilityOrder(_ lhs: PermitCapability, _ rhs: PermitCapability) -> Bool {
        let order = PermitOperation.allCases
        return (order.firstIndex(of: lhs.operation) ?? order.endIndex)
            < (order.firstIndex(of: rhs.operation) ?? order.endIndex)
    }

    private func capabilityList(_ capabilities: [PermitCapability], connection: PermitConnection,
                                status: ConnectionVisualStatus, grants: [PermitCapability: [PermitGrant]]) -> some View {
        let direct = capabilities.filter { $0.operation != .program }
        let program = PermitCapability(operation: .program)
        return HStack(spacing: 6) {
            ForEach(direct) { capability in
                capabilityChip(capability, connection: connection,
                               status: status.capabilityBadge(for: grants[capability] ?? []))
            }
            if let entries = grants[program] {
                if !direct.isEmpty { Divider().frame(height: 17).padding(.horizontal, 3) }
                capabilityChip(program, connection: connection, status: status.capabilityBadge(for: entries))
            }
        }
    }

    private func capabilityChip(_ capability: PermitCapability, connection: PermitConnection,
                                status: ConnectionVisualStatus) -> some View {
        let selected = selectedCapabilities[connection.id] == capability
        return Button {
            selectedCapabilities[connection.id] = selected ? nil : capability
        } label: {
            HStack(spacing: 6) {
                Image(systemName: operationSymbol(capability.operation))
                    .font(.system(size: 13, weight: .medium))
                if capability.operation == .program {
                    Text(capability.operation.authorizationTitle).font(.caption.weight(.medium))
                }
            }
            .padding(.horizontal, 9)
            .frame(minWidth: 35, minHeight: 25)
            .foregroundStyle(status.color)
            .background(status.color.opacity(selected ? 0.18 : 0.09), in: RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .topTrailing) {
                if status.needsCapabilityMarker {
                    Image(systemName: status.symbol)
                        .font(.system(size: 6, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 11, height: 11)
                        .background(status.color, in: Circle())
                        .overlay(Circle().strokeBorder(.white, lineWidth: 1))
                        .offset(x: 2, y: -2)
                }
            }
        }
        .buttonStyle(.plain)
        .hoverTip("\(capability.operation.displayTitle) · \(status.label)")
        .accessibilityLabel(capability.operation.displayTitle)
        .accessibilityValue(status.label)
        .accessibilityHint(selected ? "收起授权详情" : "展开授权详情")
    }

    private func operationSymbol(_ operation: PermitOperation) -> String {
        switch operation {
        case .read: "eye"
        case .write: "pencil"
        case .ddl: "tablecells"
        case .program: "play.rectangle"
        }
    }

    private func capabilityDetails(_ capability: PermitCapability, connection: PermitConnection,
                                   grants: [PermitGrant]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if capability.operation == .program {
                    Text(capability.operation.authorizationTitle).fontWeight(.medium).foregroundStyle(Palette.ink)
                    Button("重置全部启动确认") {
                        do { registry = try file.save(registry, resetting: Set(grants.map(\.id))) }
                        catch { errorMessage = "重置失败，请重新打开连接许可后再试。" }
                    }
                    .help("使用此连接的程序下次启动时需重新确认，已启动的程序不受影响")
                } else {
                    Text(capability.operation.displayTitle).fontWeight(.medium).foregroundStyle(Palette.ink)
                }
                Spacer()
                if grants.count > 1 {
                    Button("收回该能力的全部授权", role: .destructive) {
                        pendingRevoke = RevokeRequest(connection: connection, grants: grants)
                    }
                }
            }
            if capability.operation == .program {
                Text("同一项目范围默认仅首次确认，后续每次自动验权。暂停或收回只影响后续启动。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(grants) { grant in
                HStack(spacing: 8) {
                    if grant.isPaused {
                        let overlaps = grants.contains { !$0.isPaused && $0.purpose == grant.purpose }
                        Image(systemName: overlaps ? "exclamationmark.triangle.fill" : "pause.circle.fill")
                            .foregroundStyle(overlaps ? Palette.amber : ConnectionVisualStatus.grantsPaused.color)
                            .hoverTip(overlaps ? "本条已暂停，仍有相同口令的有效授权" : "本条授权已暂停")
                            .accessibilityLabel(overlaps ? "已暂停，仍有同口令授权" : "授权已暂停")
                    }
                    Text(grant.purpose)
                        .foregroundStyle(grant.isPaused ? Color.secondary : Palette.ink)
                        .lineLimit(1)
                        .help(grant.purpose)
                    Text(grantSummary(grant)).foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if capability.operation == .read && [.mysql, .redis].contains(connection.target.kind) {
                        ActionIconButton(title: "测试连接", symbol: testingGrant == grant.id ? "hourglass" : "bolt") {
                            testConnection(connection, grant: grant)
                        }
                        .disabled(grant.isPaused || testingGrant != nil || registry.pauseScope(for: connection) != nil
                                  || connection.credentialID == nil)
                    }
                    if capability.operation != .program {
                        ActionIconButton(title: "复制许可请求", symbol: "doc.on.doc") {
                            copyRequest(grant, for: connection)
                        }
                    }
                    ActionIconButton(title: grant.isPaused ? "恢复此条授权" : "暂停此条授权",
                                     symbol: grant.isPaused ? "play.fill" : "pause.fill",
                                     tint: grant.isPaused ? Palette.teal : Palette.indigo) {
                        toggleGrantPause(grant)
                    }
                    Button("调整") {
                        editor = .grant(GrantEdit(connection: connection, original: grant))
                    }
                    .accessibilityLabel("调整\(capability.operation.displayTitle) \(grant.purpose)")
                    Button("收回", role: .destructive) {
                        pendingRevoke = RevokeRequest(connection: connection, grants: [grant])
                    }
                    .accessibilityLabel("收回\(capability.operation.displayTitle) \(grant.purpose)")
                }
                if capability.operation == .program {
                    ProgramTrustList(grant: grant) { project in
                        pendingForget = (grant.id, project)
                    }
                }
            }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(8)
        .background(Palette.paper, in: RoundedRectangle(cornerRadius: 6))
    }

    private func testConnection(_ connection: PermitConnection, grant: PermitGrant) {
        testingGrant = grant.id
        let alias = connection.alias
        let purpose = grant.purpose
        Task {
            let message = await Task.detached {
                do {
                    _ = try PermitServiceClient().probe(connection: alias, purpose: purpose)
                    return "连接成功。"
                } catch let error as DatabaseReadError {
                    switch error.code {
                    case "mysql_driver_unavailable": return "请安装 MySQL 客户端库（brew install mysql-client），然后重启 Komo。"
                    case "redis_driver_unavailable": return "请安装 Redis 客户端库（brew install hiredis），然后重启 Komo。"
                    case "service_unavailable": return "本机许可服务不可用。"
                    case "connection_failed": return "无法连接，请检查地址、数据库、账号和凭据。"
                    default: return "请检查读许可、暂停状态和凭据。"
                    }
                } catch {
                    return "连接测试失败。"
                }
            }.value
            testingGrant = nil
            probeMessage = message
        }
    }

    private func grantSummary(_ grant: PermitGrant) -> String {
        "有效至 \(grant.expiresAt.formatted(date: .abbreviated, time: .shortened))"
    }

    private func copyRequest(_ grant: PermitGrant, for connection: PermitConnection) {
        let request = grant.request(for: connection.alias)
        guard let json = try? JSONEncoder().encode(request) else {
            errorMessage = "无法生成许可请求。"
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        if !pasteboard.setString(String(decoding: json, as: UTF8.self), forType: .string) {
            errorMessage = "无法复制许可请求。"
        }
    }

    private func connectionDetail(_ connection: PermitConnection, current: [PermitGrant], history: [PermitGrant],
                                  now: Date, hasCredential: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("连接资料").font(.subheadline.weight(.semibold))
                Spacer()
                ActionIconButton(title: "删除连接", symbol: "trash", tint: .red) {
                    pendingDelete = connection
                }
                if current.count > 1 {
                    Button("收回全部授权", role: .destructive) {
                        pendingRevoke = RevokeRequest(connection: connection, grants: current)
                    }
                    .controlSize(.small)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                detailRow("访问地址", value: connection.target.address)
                detailRow(connection.target.resourceLabel, value: connection.target.resource)
                detailRow("账号", value: connection.target.account)
                if connection.target.kind == .sqlServer {
                    detailRow("只读 TLS", value: connection.serverCertificate == nil ? "系统验证" : "仅信任指定证书")
                }
                detailRow("钥匙串凭据", value: hasCredential ? "已登记" : "待登记")
            }
            if !history.isEmpty {
                DisclosureGroup("授权历史") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(history.prefix(7)) { grant in
                            historyRow(grant, for: connection, now: now)
                        }
                    }
                    .padding(.top, 6)
                }
            }
        }
        .font(.callout)
    }

    private func detailRow(_ label: String, value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value.isEmpty ? "待登记" : value).textSelection(.enabled)
        }
    }

    private func historyRow(_ grant: PermitGrant, for connection: PermitConnection, now: Date) -> some View {
        let status: String
        if grant.revokedAt != nil { status = "已收回或替换" }
        else if grant.targetRevision != connection.targetRevision { status = "目标已变更" }
        else if grant.operation == .program && connection.target.kind == .redis { status = "已停用 · Redis 由项目自管" }
        else if grant.expiresAt <= now { status = "已到期" }
        else if !connection.isEnabled(grant.capability) { status = "已停用" }
        else { status = "尚未生效" }

        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(grant.operation.displayTitle).fontWeight(.medium)
                Text(grant.purpose)
                Text("授权于 \(grant.grantedAt.formatted())").foregroundStyle(.secondary)
                Text("有效至 \(grant.expiresAt.formatted())").foregroundStyle(.secondary)
                if let revokedAt = grant.revokedAt {
                    Text("收回于 \(revokedAt.formatted())").foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(status).foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Palette.paper, in: RoundedRectangle(cornerRadius: 8))
    }

    private func load() {
        do {
            registry = try file.load()
            canEdit = true
        } catch {
            errorMessage = "无法读取本地许可记录。请检查记录文件和权限。"
            canEdit = false
        }
    }

    private func persist(_ updated: PermitRegistry) -> Bool {
        do {
            registry = try file.save(updated)
            return true
        } catch {
            errorMessage = (error as? PermitStorageError)?.errorDescription ?? "无法保存本地许可记录。"
            return false
        }
    }

    @discardableResult
    private func updateRegistry(_ change: (inout PermitRegistry) -> Void) -> Bool {
        var updated = registry
        change(&updated)
        return persist(updated)
    }

    private func saveGrant(_ grant: PermitGrant, edit: GrantEdit) {
        var updated = registry
        guard updated.applyGrant(grant, replacing: edit.original?.id, at: .now,
                                 enablingCapability: edit.original == nil) else {
            errorMessage = "授权或连接已变更，请关闭后重新打开授权编辑。"
            return
        }
        if persist(updated) { editor = nil }
    }

    private func toggleGrantPause(_ grant: PermitGrant) {
        var updated = registry
        guard updated.setGrantPaused(!grant.isPaused, id: grant.id, at: .now) else {
            errorMessage = "授权已失效，请重新查看。"
            return
        }
        _ = persist(updated)
    }

    private func revoke(_ request: RevokeRequest) {
        var updated = registry
        guard let connection = updated.connections.first(where: { $0.id == request.connection.id }),
              updated.revoke(Set(request.grants.map(\.id)), for: connection, at: .now) else { return }
        _ = persist(updated)
    }

    private func deleteConnection(_ connection: PermitConnection) {
        var updated = registry
        guard updated.deleteConnection(connection.id), persist(updated) else { return }
        expandedConnections.remove(connection.id)
        selectedCapabilities.removeValue(forKey: connection.id)
        if let id = connection.credentialID, !updated.referencesCredential(id) {
            removeKeychainItem(id)
        }
    }

    private func saveConnection(_ draft: PermitConnection, secret: String, removeCredential: Bool) -> Bool {
        guard !registry.connections.contains(where: { $0.alias == draft.alias && $0.id != draft.id }) else {
            errorMessage = "连接代号已存在。"
            return false
        }
        let previous = registry.connections.first { $0.id == draft.id }
        var connection = draft
        if let previous, previous.target != draft.target {
            connection.targetRevision = UUID()
            connection.credentialID = nil
        }
        if removeCredential { connection.credentialID = nil }
        var insertedID: UUID?
        if !secret.isEmpty {
            let id = UUID()
            do {
                try PermitKeychain.insert(secret, id: id)
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
            insertedID = id
            connection.credentialID = id
        }
        var updated = registry
        if let index = updated.connections.firstIndex(where: { $0.id == connection.id }) {
            updated.connections[index] = connection
        } else {
            updated.connections.append(connection)
        }
        guard persist(updated) else {
            if let insertedID { removeKeychainItem(insertedID) }
            return false
        }
        if connection.target.kind == .sqlServer, previous?.serverCertificate != connection.serverCertificate {
            // The write already succeeded. Preserve any newly stored credential if verification fails.
            do {
                registry = try file.verifiedTLSRegistry(for: connection)
                verifiedPinID = connection.serverCertificate == nil ? nil : connection.id
            } catch {
                errorMessage = "已提交保存，但无法确认该连接的证书设置。请关闭编辑页，重新打开连接许可核对「只读 TLS」。"
                return false
            }
        }
        expandedConnections.insert(connection.id)
        if let priorID = previous?.credentialID, priorID != connection.credentialID, !updated.referencesCredential(priorID) {
            removeKeychainItem(priorID)
        }
        return true
    }

    private func removeKeychainItem(_ id: UUID) {
        do {
            try PermitKeychain.remove(id)
        } catch {
            errorMessage = "旧凭据未能从钥匙串移除，请在钥匙串访问中处理 Komo 的连接凭据。"
        }
    }
}

private struct ConnectionPermitEditor: View {
    @Environment(\.dismiss) private var dismiss
    let original: PermitConnection
    @Binding var errorMessage: String?
    let onSave: (PermitConnection, String, Bool) -> Bool
    @State private var draft: PermitConnection
    @State private var secret = ""
    @State private var removeCredential = false

    init(connection: PermitConnection, errorMessage: Binding<String?>,
         onSave: @escaping (PermitConnection, String, Bool) -> Bool) {
        original = connection
        _errorMessage = errorMessage
        self.onSave = onSave
        _draft = State(initialValue: connection)
    }

    private var canSavePinOnly: Bool {
        !original.alias.isEmpty && draft.target == original.target && draft.alias == original.alias &&
        draft.displayName == original.displayName && draft.serverCertificate == original.serverCertificate &&
        secret.isEmpty && !removeCredential && canSave
    }

    private func accept(_ confirmation: ConfirmedCertificate) {
        let shouldSave = confirmation.saveImmediately && canSavePinOnly
        do {
            var current = draft
            try confirmation.apply(to: &current)
            draft = current
            errorMessage = nil
            if shouldSave, onSave(current, "", false) { dismiss() }
        } catch {
            errorMessage = "目标已变化或证书已失效，未保存。请重新获取。"
            return
        }
    }

    private func save() {
        guard canSave else { return }
        errorMessage = nil
        let name = draft.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        draft.displayName = name.isEmpty ? nil : name
        if onSave(draft, secret, removeCredential) { dismiss() }
    }

    private var canSave: Bool {
        guard draft.isValid else { return false }
        if draft.canAuthorize { return true }
        return draft.target == original.target && draft.alias == original.alias
            && draft.displayTitle != original.displayTitle && secret.isEmpty && !removeCredential
    }

    var body: some View {
        Form {
            Section("连接") {
                let defaultName = original.importedAuthorization?.title ?? original.alias
                TextField("连接描述", text: Binding(
                    get: { draft.displayName ?? "" },
                    set: { draft.displayName = $0 }
                ), prompt: Text(defaultName.isEmpty ? "例如：测试库" : defaultName))
                TextField("连接代号", text: $draft.alias, prompt: Text("小写字母、数字、- 或 _"))
                Picker("类型", selection: $draft.target.kind) {
                    ForEach(ConnectionKind.allCases) { Text($0.label).tag($0) }
                }
                .onChange(of: draft.target.kind) { previous, kind in
                    guard previous != kind else { return }
                    if kind == .redis || previous == .redis {
                        draft.target.resource = kind.newTarget.resource
                        draft.target.account = kind.newTarget.account
                    }
                    secret = ""
                }
                TextField("访问地址", text: $draft.target.address,
                          prompt: Text("主机或主机:\(String(draft.target.kind.defaultPort))"))
                TextField(draft.target.resourceLabel, text: $draft.target.resource)
                TextField(draft.target.kind == .redis ? "ACL 用户" : "账号", text: $draft.target.account)
                if draft.target.kind == .redis {
                    Text("库编号填非负整数。仅使用密码时，用户填 default。试连使用普通 TCP，仅适用于可信网络。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !original.alias.isEmpty && original.target != draft.target {
                    Text("变更目标后，原有授权失效，须重新登记凭据。")
                        .foregroundStyle(.secondary)
                }
            }
            if draft.target.kind == .sqlServer {
                SQLServerTrustEditor(certificate: $draft.serverCertificate, target: draft.target,
                                     saveImmediately: canSavePinOnly, onConfirm: accept)
                if draft.serverCertificate != original.serverCertificate {
                    Text("TLS 设置尚未保存。请点「保存」使其生效。")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Section("本机钥匙串") {
                SecureField("新凭据", text: $secret, prompt: Text("密码或令牌"))
                    .disabled(removeCredential || !draft.target.isComplete)
                if original.credentialID != nil {
                    Toggle("移除已登记凭据", isOn: $removeCredential)
                        .disabled(!secret.isEmpty)
                }
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) {
                    errorMessage = nil
                    dismiss()
                }
                Button("保存", action: save)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .formStyle(.grouped)
        .frame(width: draft.target.kind == .sqlServer ? 560 : 500,
               height: draft.target.kind == .sqlServer ? 660 : (draft.target.kind == .redis ? 500 : 460))
    }
}

private struct SQLServerTrustEditor: View {
    @Binding var certificate: Data?
    let target: ConnectionTarget
    let saveImmediately: Bool
    let onConfirm: (ConfirmedCertificate) -> Void
    @State private var confirmed: ConfirmedCertificate?
    @State private var importing = false
    @State private var candidate: ServerCertificate?
    @State private var problem: String?
    @State private var fetchID: UUID?
    @State private var matched = false

    private func fetch(_ id: UUID) async {
        defer { if fetchID == id { fetchID = nil } }
        do {
            let result = try await SQLServerRead().fetchCertificate(for: target)
            guard fetchID == id, !Task.isCancelled else { return }
            if certificate == result.der { matched = true }
            else { candidate = result }
        } catch {
            guard fetchID == id, !Task.isCancelled else { return }
            switch (error as? DatabaseReadError)?.code {
            case "tls_not_supported": problem = "服务器未同意加密，已停止获取。"
            case "connection_timeout", "query_timeout": problem = "获取超时，请核对网络与服务状态。"
            case "certificate_expired": problem = "服务器出示的证书已过期，无法信任。"
            case "certificate_not_yet_valid": problem = "证书尚未生效，请核对本机时间。"
            case "sqlserver_driver_unavailable": problem = "证书组件不可用，请检查 Komo 安装。"
            case let code?: problem = SQLServerRead.guidance[code] ?? "无法获取证书，请检查目标与 TLS 配置。"
            default: problem = "获取失败，未更改证书。"
            }
        }
    }

    var body: some View {
        Section("SQL Server · TLS") {
            HStack {
                Label(certificate == nil ? "系统验证" : "仅信任指定证书",
                      systemImage: certificate == nil ? "lock.shield" : "pin.fill")
                Spacer()
                if fetchID != nil {
                    ProgressView().controlSize(.small)
                    Button("取消获取") { fetchID = nil }
                } else {
                    Button("从服务器获取") {
                        problem = nil
                        matched = false
                        fetchID = UUID()
                    }
                    .disabled(!target.isComplete)
                    .help("只获取服务器公钥证书，不登录数据库")
                    Menu("更多") {
                        Button("从文件导入…") { importing = true; matched = false }
                            .disabled(!target.isComplete)
                        if certificate != nil {
                            Button("恢复系统验证") { certificate = nil; problem = nil; matched = false }
                        }
                    }.fixedSize()
                }
            }
            if matched {
                Label("服务器证书与当前证书一致", systemImage: "checkmark.circle")
                    .font(.caption).foregroundStyle(.green)
            }
            if let certificate, let pin = try? ServerCertificate(data: certificate) {
                details(pin)
            } else if certificate != nil {
                Text("证书无效，读取已阻止。请重新导入。").foregroundStyle(.red)
            } else {
                Text("默认验证证书链和主机名。获取时只进行 TLS 握手，不发送账号、密码或 SQL。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
        }
        .task(id: fetchID) {
            if let fetchID { await fetch(fetchID) }
        }
        .onChange(of: target) {
            fetchID = nil
            confirmed = nil
            candidate = nil
            matched = false
            problem = nil
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: ["cer", "crt", "der", "pem"].compactMap {
            UTType(filenameExtension: $0)
        }) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let pin = try ServerCertificate(file: url)
                try pin.validate()
                problem = nil
                candidate = pin
            } catch {
                problem = "请使用一张有效期内的 DER 或 PEM 服务器公钥证书，不含私钥或证书链。"
            }
        }
        .sheet(isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } }),
               onDismiss: {
                   // Do not dismiss the connection editor while the certificate sheet is still presented.
                   guard let selection = confirmed else { return }
                   confirmed = nil
                   onConfirm(selection)
               }) {
            if let pin = candidate {
                VStack(alignment: .leading, spacing: 14) {
                    Label(certificate == nil ? "信任这台服务器的证书？" : "服务器证书已更换，请重新核对",
                          systemImage: certificate == nil ? "lock.shield" : "exclamationmark.triangle")
                        .font(.headline)
                    Text(target.address).textSelection(.enabled)
                    if let certificate, let old = try? ServerCertificate(data: certificate) {
                        HStack(alignment: .top, spacing: 16) {
                            VStack(alignment: .leading) { Text("当前证书").bold(); details(old) }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Divider()
                            VStack(alignment: .leading) { Text("新证书").bold(); details(pin) }
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.fixedSize(horizontal: false, vertical: true)
                    } else {
                        details(pin)
                    }
                    Text("获取到证书不能单独证明服务器身份。请确认网络和目标可信，有疑问时通过独立渠道核对指纹。保存后仅此连接以证书精确匹配替代系统证书链和主机名验证。")
                        .fixedSize(horizontal: false, vertical: true)
                    if !saveImmediately {
                        Text("确认后请在编辑页保存其他改动。").foregroundStyle(.secondary)
                    }
                    HStack {
                        Spacer()
                        Button("取消", role: .cancel) { candidate = nil }.keyboardShortcut(.cancelAction)
                        Button(saveImmediately ? "信任并保存" : "使用此证书") {
                            confirmed = ConfirmedCertificate(pin: pin, target: target, saveImmediately: saveImmediately)
                            candidate = nil
                        }
                    }
                }.padding(24).frame(width: certificate == nil ? 490 : 600)
            }
        }
    }

    private func details(_ pin: ServerCertificate) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(pin.subject).lineLimit(2)
            Text("\(pin.starts.formatted()) – \(pin.expires.formatted())")
                .foregroundStyle(.secondary)
            Text("SHA-256  " + pin.fingerprint).font(.system(.caption, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if (try? pin.validate()) == nil {
                Text("证书不在有效期内，读取已阻止。").foregroundStyle(.red)
            }
        }.font(.caption)
    }
}

private struct ConnectionGrantEditor: View {
    @Environment(\.dismiss) private var dismiss
    let connection: PermitConnection
    let isEditing: Bool
    let capability: PermitCapability?
    @Binding var errorMessage: String?
    let onSave: (PermitGrant) -> Void
    @State private var operation: PermitOperation
    @State private var purpose: String
    @State private var draftID = UUID()
    @State private var expiresAt: Date

    init(connection: PermitConnection, original: PermitGrant?, initialOperation: PermitOperation,
         errorMessage: Binding<String?>, onSave: @escaping (PermitGrant) -> Void) {
        self.connection = connection
        isEditing = original != nil
        capability = original?.capability
        _errorMessage = errorMessage
        self.onSave = onSave
        let selected = original?.operation ?? initialOperation
        _operation = State(initialValue: selected)
        _purpose = State(initialValue: original?.purpose ?? selected.defaultPurpose)
        _expiresAt = State(initialValue: original?.expiresAt ?? Date.now.addingTimeInterval(3600))
    }

    private var grant: PermitGrant {
        PermitGrant(id: draftID, connectionID: connection.id, targetRevision: connection.targetRevision,
                    operation: operation, purpose: purpose,
                    source: "本机手动授权", expiresAt: expiresAt, grantedAt: .now)
    }

    var body: some View {
        Form {
            if operation == .program {
                Section {
                    LabeledContent(connection.target.resourceLabel, value: connection.target.resource)
                    LabeledContent("数据库账号", value: connection.target.account)
                } header: {
                    Label("\(operation.authorizationTitle) · \(connection.alias)", systemImage: "play.rectangle")
                } footer: {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("复用已登记的连接。项目目录仅首次确认，含子目录及新增、修改的脚本或 JAR，每次启动仍验权。", systemImage: "hand.raised")
                        Label("程序使用账号的实际权限。直接授权不限制程序。只允许读取时，请使用只读账号。", systemImage: "key")
                    }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            Section(operation == .program ? "程序运行许可" : "\(operation.authorizationTitle) · \(connection.alias)") {
                if operation != .program {
                    if let capability {
                        LabeledContent("许可类型", value: capability.label)
                    } else {
                        Picker("许可类型", selection: $operation) {
                            ForEach(connection.target.kind.directOperations) {
                                Text($0.label).tag($0)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }
                TextField("口令", text: $purpose)
                DatePicker("有效至", selection: $expiresAt)
                if !isEditing && !connection.isEnabled(grant.capability) {
                    Text("这项能力此前已停用，保存后只启用本次填写的范围。")
                        .foregroundStyle(.secondary)
                }
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) {
                    errorMessage = nil
                    dismiss()
                }
                Button(isEditing ? "保存调整" : "保存授权") {
                    errorMessage = nil
                    let current = grant
                    if current.isValid { onSave(current) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!grant.isValid)
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: operation == .program ? 434 : 300)
    }
}
