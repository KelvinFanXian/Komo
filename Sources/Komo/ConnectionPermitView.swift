import SwiftUI

struct ConnectionPermitView: View {
    @State private var registry = PermitRegistry()
    @State private var search = ""
    @State private var collapsedGroups: Set<PermitGroup> = []
    @State private var expandedConnections: Set<UUID> = []
    @State private var editor: Editor?
    @State private var pendingRevoke: RevokeRequest?
    @State private var errorMessage: String?
    @State private var canEdit = false

    private let file = PermitFile.local

    private enum Editor: Identifiable {
        case connection(PermitConnection)
        case grant(PermitConnection)

        var id: String {
            switch self {
            case .connection(let connection): "connection-\(connection.id)"
            case .grant(let connection): "grant-\(connection.id)"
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
        .sheet(item: $editor) { item in
            switch item {
            case .connection(let connection):
                ConnectionPermitEditor(connection: connection, errorMessage: $errorMessage, onSave: saveConnection)
            case .grant(let connection):
                ConnectionGrantEditor(connection: connection, errorMessage: $errorMessage) { grant in
                    if updateRegistry({ $0.grants.append(grant) }) { editor = nil }
                }
            }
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
            Button("新增连接", systemImage: "plus") {
                editor = .connection(PermitConnection())
            }
            .disabled(!canEdit)
            Spacer()
            TextField("搜索连接、环境或类型", text: $search)
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
            Button(registry.allPaused ? "取消全局暂停" : "暂停全部许可",
                   systemImage: registry.allPaused ? "play.fill" : "pause.fill") {
                updateRegistry { $0.setAllPaused(!$0.allPaused) }
            }
            .tint(registry.allPaused ? Palette.indigo : .red)
            .help("应用于全部数据库和 API，保留每项授权及其有效期")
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
                                   description: Text("点「新增连接」登记数据库或 API。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
            let visible = registry.connections.filter { connection in
                query.isEmpty || [connection.alias, connection.importedAuthorization?.title ?? "",
                                  connection.target.environment, connection.target.kind.label, connection.group.title]
                    .contains { $0.localizedCaseInsensitiveContains(query) }
            }.sorted { $0.alias.localizedStandardCompare($1.alias) == .orderedAscending }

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
                        Image(systemName: group == .database ? "cylinder" : "network")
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
                    Text("整组已暂停").font(.caption).foregroundStyle(Palette.amber)
                }
                Spacer()
                ActionIconButton(title: paused ? "取消\(group.title)分组暂停" : "暂停全部\(group.title)许可",
                                 symbol: paused ? "play.fill" : "power", tint: paused ? Palette.indigo : .red) {
                    updateRegistry { $0.setPaused(!paused, for: group) }
                }
            }
            if !collapsed {
                ForEach(connections) { connection in
                    connectionCard(connection, now: now)
                }
            }
        }
    }

    private func connectionCard(_ connection: PermitConnection, now: Date) -> some View {
        let expanded = expandedConnections.contains(connection.id)
        let hasCredential = connection.credentialID.map(PermitKeychain.exists) ?? false
        let grants = registry.grants.filter { $0.connectionID == connection.id }.sorted { $0.grantedAt > $1.grantedAt }
        let current = grants.filter { $0.isCurrent(for: connection, at: now) }
        let pause = registry.pauseScope(for: connection)
        let status = cardStatus(pause: pause, hasCredential: hasCredential, hasGrants: !current.isEmpty)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 15) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(status.color)
                    .frame(width: 6, height: 51)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(connection.importedAuthorization?.title ?? connection.alias)
                        .font(.headline)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                    Text(connectionSubtitle(connection))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        Text(status.label).foregroundStyle(status.color)
                        if pause != nil && !hasCredential {
                            Text("凭据待登记").foregroundStyle(.secondary)
                        }
                        if !current.isEmpty {
                            Text("\(current.count) 项授权").foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption.weight(.medium))
                }
                Spacer(minLength: 4)
                cardActions(connection, grants: current, expanded: expanded)
            }
            if expanded {
                Divider()
                connectionDetail(connection, grants: grants, now: now, hasCredential: hasCredential, pause: pause)
            }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 15)
        .background(.white, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.ink.opacity(0.07)))
    }

    private func connectionSubtitle(_ connection: PermitConnection) -> String {
        let name = connection.importedAuthorization == nil ? "" : connection.alias
        return [name, connection.target.kind.label, connection.target.environment]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func cardStatus(pause: PermitPauseScope?, hasCredential: Bool, hasGrants: Bool)
        -> (label: String, color: Color) {
        if let pause { return (pauseLabel(pause), Palette.amber) }
        if !hasCredential { return ("凭据待登记", Palette.amber) }
        return hasGrants ? ("许可有效", Palette.teal) : ("未授权", .secondary)
    }

    private func pauseLabel(_ scope: PermitPauseScope) -> String {
        switch scope {
        case .all: "全局已暂停"
        case .group: "分组已暂停"
        case .connection: "连接已暂停"
        }
    }

    private func cardActions(_ connection: PermitConnection, grants: [PermitGrant], expanded: Bool) -> some View {
        HStack(spacing: 8) {
            if connection.target.isComplete {
                Button("授权", systemImage: "plus.circle") { editor = .grant(connection) }
            } else {
                Button("补全资料", systemImage: "pencil") { editor = .connection(connection) }
            }
            Menu {
                ForEach(grants) { grant in
                    Button("\(grantLabel(grant)) · \(grant.purpose)", role: .destructive) {
                        pendingRevoke = RevokeRequest(connection: connection, grants: [grant])
                    }
                }
                if grants.count > 1 {
                    Divider()
                    Button("收回全部 \(grants.count) 项授权", role: .destructive) {
                        pendingRevoke = RevokeRequest(connection: connection, grants: grants)
                    }
                }
            } label: {
                Label("收回", systemImage: "minus.circle")
            }
            .disabled(grants.isEmpty)
            .help(grants.isEmpty ? "当前没有可收回的授权" : "收回单项或全部授权")
            ActionIconButton(title: connection.paused ? "取消连接暂停" : "暂停此连接",
                             symbol: connection.paused ? "play.fill" : "pause.fill",
                             tint: connection.paused ? Palette.indigo : Palette.amber) {
                updateRegistry { registry in
                    if let index = registry.connections.firstIndex(where: { $0.id == connection.id }) {
                        registry.connections[index].paused.toggle()
                    }
                }
            }
            ActionIconButton(title: expanded ? "收起连接详情" : "查看连接详情",
                             symbol: expanded ? "chevron.up" : "chevron.down") {
                if expanded { expandedConnections.remove(connection.id) } else { expandedConnections.insert(connection.id) }
            }
        }
        .controlSize(.small)
    }

    private func connectionDetail(_ connection: PermitConnection, grants: [PermitGrant], now: Date,
                                  hasCredential: Bool, pause: PermitPauseScope?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("连接资料").font(.subheadline.weight(.semibold))
                Spacer()
                Button("编辑连接和凭据", systemImage: "pencil") { editor = .connection(connection) }
                    .controlSize(.small)
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                detailRow("访问地址", value: connection.target.address)
                detailRow(connection.group == .api ? "账套或服务" : "数据库", value: connection.target.resource)
                detailRow("账号", value: connection.target.account)
                detailRow("钥匙串凭据", value: hasCredential ? "已登记" : "待登记")
            }
            Text("Komo 执行许可").font(.subheadline.weight(.semibold))
            if grants.isEmpty {
                Text("尚无执行许可").foregroundStyle(.secondary)
            } else {
                ForEach(grants) { grant in
                    grantRow(grant, for: connection, now: now, hasCredential: hasCredential, pause: pause)
                }
            }
            if let imported = connection.importedAuthorization {
                DisclosureGroup("原授权记录") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(imported.fields, id: \.label) { field in
                            LabeledContent {
                                Text(field.value).textSelection(.enabled)
                            } label: {
                                Text(field.label).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.top, 8)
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

    private func grantLabel(_ grant: PermitGrant) -> String {
        grant.route.isEmpty ? grant.operation.label : "\(grant.operation.label) \(grant.route)"
    }

    private func grantRow(_ grant: PermitGrant, for connection: PermitConnection,
                          now: Date, hasCredential: Bool, pause: PermitPauseScope?) -> some View {
        let status: String
        if grant.revokedAt != nil { status = "已收回" }
        else if grant.targetRevision != connection.targetRevision { status = "目标已变更" }
        else if grant.expiresAt <= now { status = "已到期" }
        else if grant.grantedAt > now { status = "尚未生效" }
        else if let pause { status = pauseLabel(pause) }
        else if !hasCredential { status = "凭据待登记" }
        else { status = "有效" }

        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(grantLabel(grant)).fontWeight(.medium)
                Text(grant.purpose)
                if !grant.batch.isEmpty { Text("批次 \(grant.batch)") }
                Text("授权于 \(grant.grantedAt.formatted()) · \(grant.source)").foregroundStyle(.secondary)
                Text("有效至 \(grant.expiresAt.formatted())").foregroundStyle(.secondary)
                if let revokedAt = grant.revokedAt {
                    Text("收回于 \(revokedAt.formatted())").foregroundStyle(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(status).foregroundStyle(.secondary)
                if grant.isCurrent(for: connection, at: now) {
                    Button("收回", role: .destructive) {
                        pendingRevoke = RevokeRequest(connection: connection, grants: [grant])
                    }
                    .controlSize(.small)
                }
            }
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

    private func revoke(_ request: RevokeRequest) {
        var updated = registry
        guard let connection = updated.connections.first(where: { $0.id == request.connection.id }),
              updated.revoke(Set(request.grants.map(\.id)), for: connection, at: .now) else { return }
        _ = persist(updated)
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
        expandedConnections.insert(connection.id)
        if let priorID = previous?.credentialID, priorID != connection.credentialID {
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

    var body: some View {
        Form {
            Section("连接") {
                TextField("连接代号", text: $draft.alias, prompt: Text("小写字母、数字、- 或 _"))
                Picker("类型", selection: $draft.target.kind) {
                    ForEach(ConnectionKind.allCases) { Text($0.label).tag($0) }
                }
                TextField("目标环境", text: $draft.target.environment)
                TextField("访问地址", text: $draft.target.address,
                          prompt: Text(draft.target.kind == .api ? "https://example.invalid" : "主机或主机:端口"))
                TextField(draft.target.kind == .api ? "账套或服务" : "数据库", text: $draft.target.resource)
                TextField("账号", text: $draft.target.account)
                if !original.alias.isEmpty && original.target != draft.target {
                    Text("变更目标后，原有授权失效，须重新登记凭据。")
                        .foregroundStyle(.secondary)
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
                Button("保存") {
                    errorMessage = nil
                    if onSave(draft, secret, removeCredential) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.isValid || !draft.target.isComplete)
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 450)
    }
}

private struct ConnectionGrantEditor: View {
    @Environment(\.dismiss) private var dismiss
    let connection: PermitConnection
    @Binding var errorMessage: String?
    let onSave: (PermitGrant) -> Void
    @State private var operation: PermitOperation
    @State private var route = ""
    @State private var purpose = ""
    @State private var batch = ""
    @State private var source = "本机手动授权"
    @State private var expiresAt = Date.now.addingTimeInterval(3600)

    init(connection: PermitConnection, errorMessage: Binding<String?>, onSave: @escaping (PermitGrant) -> Void) {
        self.connection = connection
        _errorMessage = errorMessage
        self.onSave = onSave
        _operation = State(initialValue: connection.target.kind == .api ? .get : .read)
    }

    private var grant: PermitGrant {
        PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision, operation: operation,
                    route: operation.isAPI ? route : "", purpose: purpose, batch: operation.supportsBatch ? batch : "",
                    source: source, expiresAt: expiresAt, grantedAt: .now)
    }

    var body: some View {
        Form {
            Section("授权给 \(connection.alias)") {
                Picker("操作", selection: $operation) {
                    ForEach(PermitOperation.allCases.filter { $0.isAPI == (connection.target.kind == .api) }) {
                        Text($0.label).tag($0)
                    }
                }
                if operation.isAPI { TextField("接口路径", text: $route, prompt: Text("/资源路径")) }
                TextField("用途", text: $purpose)
                if operation.supportsBatch {
                    TextField(operation.requiresBatch ? "批次编号" : "批次编号（可选）", text: $batch)
                }
                TextField("授权来源", text: $source)
                DatePicker("有效至", selection: $expiresAt)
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
                Button("保存授权") {
                    errorMessage = nil
                    let current = grant
                    if current.isValid { onSave(current) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!grant.isValid)
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 450)
    }
}
