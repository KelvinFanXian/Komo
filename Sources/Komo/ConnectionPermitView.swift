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

    private struct GrantEdit {
        let connection: PermitConnection
        let capability: PermitCapability?
        var original: PermitGrant?
        var enableOnSave = false
    }

    private enum Editor: Identifiable {
        case connection(PermitConnection)
        case grant(GrantEdit)

        var id: String {
            switch self {
            case .connection(let connection): "connection-\(connection.id)"
            case .grant(let edit): "grant-\(edit.original?.id ?? edit.connection.id)"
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
            case .grant(let edit):
                ConnectionGrantEditor(connection: edit.connection, capability: edit.capability,
                                      original: edit.original, errorMessage: $errorMessage) { grant in
                    saveGrant(grant, edit: edit)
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
        let enabled = current.filter { connection.isEnabled($0.capability) }
        let status = cardStatus(pause: pause, hasCredential: hasCredential, hasGrants: !enabled.isEmpty)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(status.color)
                    .frame(width: 5, height: 36)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(connection.importedAuthorization?.title ?? connection.alias)
                            .font(.headline)
                            .foregroundStyle(Palette.ink)
                            .lineLimit(1)
                        Text(status.label)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(status.color)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(status.color.opacity(0.10), in: Capsule())
                            .fixedSize()
                    }
                    HStack(spacing: 8) {
                        Text(connectionSubtitle(connection))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if pause != nil && !hasCredential {
                            Text("凭据待登记").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 4)
                cardActions(connection, grants: current, hasCredential: hasCredential, expanded: expanded)
            }
            permissionOverview(connection, grants: current, hasCredential: hasCredential, pause: pause)
            if expanded {
                Divider()
                let history = grants.filter { !$0.isCurrent(for: connection, at: now) }
                connectionDetail(connection, history: history, now: now, hasCredential: hasCredential)
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 11)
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

    private func cardActions(_ connection: PermitConnection, grants: [PermitGrant], hasCredential: Bool,
                             expanded: Bool) -> some View {
        HStack(spacing: 8) {
            if !connection.target.isComplete {
                Button("补全连接资料", systemImage: "pencil") { editor = .connection(connection) }
            } else if !hasCredential {
                Button("登记凭据", systemImage: "key") { editor = .connection(connection) }
            }
            if grants.count > 1 {
                Button("收回全部", role: .destructive) {
                    pendingRevoke = RevokeRequest(connection: connection, grants: grants)
                }
            }
            Button(connection.paused ? "取消连接暂停" : "暂停连接",
                   systemImage: connection.paused ? "play.fill" : "pause.fill") {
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

    private func permissionOverview(_ connection: PermitConnection, grants: [PermitGrant], hasCredential: Bool,
                                    pause: PermitPauseScope?) -> some View {
        let capabilities = capabilities(for: connection)
        let columns = connection.group == .database
            ? Array(repeating: GridItem(.flexible(minimum: 0), spacing: 12, alignment: .leading), count: 3)
            : [GridItem(.adaptive(minimum: 200), spacing: 12, alignment: .leading)]
        return VStack(alignment: .leading, spacing: 6) {
            if connection.group == .api {
                HStack {
                    Text(capabilities.isEmpty ? "尚无接口权限" : "接口权限")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("新增接口权限", systemImage: "plus") {
                        editor = .grant(GrantEdit(connection: connection, capability: nil, enableOnSave: true))
                    }
                    .disabled(!connection.target.isComplete)
                }
                .font(.callout)
            }
            if !capabilities.isEmpty {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                    ForEach(capabilities) { capability in
                        capabilityCheckbox(capability, connection: connection,
                                           hasGrants: grants.contains { $0.capability == capability },
                                           hasCredential: hasCredential, pause: pause)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Palette.paper, in: RoundedRectangle(cornerRadius: 8))
            }
            if !grants.isEmpty {
                ForEach(capabilities) { capability in
                    let matching = grants.filter { $0.capability == capability }
                    if !matching.isEmpty {
                        capabilityDetails(capability, connection: connection, grants: matching)
                    }
                }
            }
            if let source = connection.importedAuthorization?.fields.first(where: {
                $0.label == "权限" || $0.label == "接口权限"
            }) {
                Text("原清单（仅供追溯） · \(source.value)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(source.value)
                    .textSelection(.enabled)
            }
        }
        .controlSize(.small)
    }

    private func capabilities(for connection: PermitConnection) -> [PermitCapability] {
        if connection.group == .database {
            return [PermitOperation.read, .write, .ddl].map { PermitCapability(operation: $0) }
        }
        return Set(registry.grants.filter {
            $0.connectionID == connection.id && $0.targetRevision == connection.targetRevision
        }.map(\.capability)).sorted { $0.label < $1.label }
    }

    private func capabilityCheckbox(_ capability: PermitCapability, connection: PermitConnection,
                                    hasGrants: Bool, hasCredential: Bool, pause: PermitPauseScope?) -> some View {
        let checked = hasGrants && connection.isEnabled(capability)
        let state = cardStatus(pause: pause, hasCredential: hasCredential, hasGrants: hasGrants)
        let status = hasGrants ? checked ? state.label : "已停用" : "未授权"
        let label: String
        switch capability.operation {
        case .read: label = "读"
        case .write: label = "写"
        default: label = capability.label
        }
        return HStack(spacing: 6) {
            Toggle(isOn: Binding(
                get: { checked },
                set: { enabled in
                    if enabled && !hasGrants {
                        editor = .grant(GrantEdit(connection: connection, capability: capability, enableOnSave: true))
                    } else {
                        updateRegistry { registry in
                            if let index = registry.connections.firstIndex(where: { $0.id == connection.id }) {
                                registry.connections[index].setEnabled(enabled, for: capability)
                            }
                        }
                    }
                }
            )) {
                Text(label)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .toggleStyle(.checkbox)
            .font(.callout.weight(.medium))
            .foregroundStyle(Palette.ink)
            .disabled(!connection.target.isComplete)
            .help("\(capability.label) · \(hasGrants ? "启用或停用此能力" : "勾选后填写授权范围")")
            .accessibilityLabel("\(connection.alias) \(capability.label)")
            .accessibilityHint(status)
            Text(status)
                .font(.caption2)
                .foregroundStyle(checked ? state.color : Color.secondary)
                .fixedSize()
        }
    }

    private func capabilityDetails(_ capability: PermitCapability, connection: PermitConnection,
                                   grants: [PermitGrant]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(capability.label).fontWeight(.medium).foregroundStyle(Palette.ink)
                Spacer()
                Button("新增授权") {
                    editor = .grant(GrantEdit(connection: connection, capability: capability))
                }
            }
            ForEach(grants) { grant in
                HStack(spacing: 8) {
                    Text(grant.purpose)
                        .lineLimit(1)
                        .help(grant.purpose)
                    Text(grantSummary(grant)).foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("调整") {
                        editor = .grant(GrantEdit(connection: connection, capability: capability, original: grant))
                    }
                    .accessibilityLabel("调整\(capability.label)授权 \(grant.purpose)")
                    Button("收回", role: .destructive) {
                        pendingRevoke = RevokeRequest(connection: connection, grants: [grant])
                    }
                    .accessibilityLabel("收回\(capability.label)授权 \(grant.purpose)")
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private func grantSummary(_ grant: PermitGrant) -> String {
        let expiry = "有效至 \(grant.expiresAt.formatted(date: .abbreviated, time: .shortened))"
        return grant.batch.isEmpty ? expiry : "批次 \(grant.batch) · \(expiry)"
    }

    private func connectionDetail(_ connection: PermitConnection, history: [PermitGrant],
                                  now: Date, hasCredential: Bool) -> some View {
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
            if !history.isEmpty {
                DisclosureGroup("已失效的授权记录") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(history) { grant in
                            historyRow(grant, for: connection, now: now)
                        }
                    }
                    .padding(.top, 6)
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

    private func historyRow(_ grant: PermitGrant, for connection: PermitConnection, now: Date) -> some View {
        let status: String
        if grant.revokedAt != nil { status = "已收回或替换" }
        else if grant.targetRevision != connection.targetRevision { status = "目标已变更" }
        else if grant.expiresAt <= now { status = "已到期" }
        else { status = "尚未生效" }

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
                                 enablingCapability: edit.enableOnSave) else {
            errorMessage = "授权或连接已变更，请关闭后重新打开授权编辑。"
            return
        }
        if persist(updated) { editor = nil }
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
    let isEditing: Bool
    let capability: PermitCapability?
    @Binding var errorMessage: String?
    let onSave: (PermitGrant) -> Void
    @State private var operation: PermitOperation
    @State private var route: String
    @State private var purpose: String
    @State private var batch: String
    @State private var source: String
    @State private var expiresAt: Date

    init(connection: PermitConnection, capability: PermitCapability?, original: PermitGrant?,
         errorMessage: Binding<String?>, onSave: @escaping (PermitGrant) -> Void) {
        self.connection = connection
        isEditing = original != nil
        self.capability = capability
        _errorMessage = errorMessage
        self.onSave = onSave
        _operation = State(initialValue: capability?.operation ?? .get)
        _route = State(initialValue: capability?.route ?? "")
        _purpose = State(initialValue: original?.purpose ?? "")
        _batch = State(initialValue: original?.batch ?? "")
        _source = State(initialValue: original?.source ?? "本机手动授权")
        _expiresAt = State(initialValue: original?.expiresAt ?? Date.now.addingTimeInterval(3600))
    }

    private var grant: PermitGrant {
        PermitGrant(connectionID: connection.id, targetRevision: connection.targetRevision, operation: operation,
                    route: operation.isAPI ? route : "", purpose: purpose, batch: operation.supportsBatch ? batch : "",
                    source: source, expiresAt: expiresAt, grantedAt: .now)
    }

    var body: some View {
        Form {
            Section(isEditing ? "调整 \(connection.alias) 的授权" : "授权给 \(connection.alias)") {
                if let capability {
                    LabeledContent("能力", value: capability.label)
                } else {
                    Picker("HTTP 方法", selection: $operation) {
                        ForEach(PermitOperation.allCases.filter(\.isAPI)) { Text($0.label).tag($0) }
                    }
                    TextField("接口路径", text: $route, prompt: Text("/资源路径"))
                }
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
        .frame(width: 500, height: 450)
    }
}
