import SwiftUI

struct ConnectionPermitView: View {
    @State private var registry = PermitRegistry()
    @State private var selection: UUID?
    @State private var editor: Editor?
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

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(registry.connections.sorted { $0.alias < $1.alias }) { connection in
                    Label(connection.alias, systemImage: connection.target.kind == .api ? "network" : "cylinder")
                        .tag(connection.id)
                }
            }
            .navigationSplitViewColumnWidth(min: 175, ideal: 205)
            .toolbar {
                Button("新增连接", systemImage: "plus") {
                    editor = .connection(PermitConnection())
                }
                .disabled(!canEdit)
            }
        } detail: {
            if let connection = registry.connections.first(where: { $0.id == selection }) {
                connectionDetail(connection)
            } else if !canEdit {
                ContentUnavailableView("许可记录不可用", systemImage: "exclamationmark.lock",
                                       description: Text("恢复本地记录后可重新打开此窗口。"))
            } else {
                ContentUnavailableView("选择一个连接", systemImage: "lock.shield",
                                       description: Text("从左侧选择连接，或点加号新增。"))
            }
        }
        .task { load() }
        .sheet(item: $editor) { item in
            switch item {
            case .connection(let connection):
                ConnectionPermitEditor(connection: connection, errorMessage: $errorMessage, onSave: saveConnection)
            case .grant(let connection):
                ConnectionGrantEditor(connection: connection, errorMessage: $errorMessage) { grant in
                    var updated = registry
                    updated.grants.append(grant)
                    if persist(updated) { editor = nil }
                }
            }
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

    private func connectionDetail(_ connection: PermitConnection) -> some View {
        let hasCredential = connection.credentialID.map(PermitKeychain.exists) ?? false
        let grants = registry.grants.filter { $0.connectionID == connection.id }
            .sorted { $0.grantedAt > $1.grantedAt }

        return Form {
            Section("连接") {
                LabeledContent("连接代号", value: connection.alias)
                LabeledContent("类型", value: connection.target.kind.label)
                LabeledContent("目标环境", value: registeredValue(connection.target.environment))
                LabeledContent("访问地址", value: registeredValue(connection.target.address))
                LabeledContent(connection.target.kind == .api ? "账套或服务" : "数据库",
                               value: registeredValue(connection.target.resource))
                LabeledContent("账号", value: registeredValue(connection.target.account))
                LabeledContent("钥匙串凭据", value: hasCredential ? "已登记" : "待登记")
                Toggle("暂停此连接", isOn: Binding(
                    get: { connection.paused },
                    set: { paused in
                        var updated = registry
                        if let index = updated.connections.firstIndex(where: { $0.id == connection.id }) {
                            updated.connections[index].paused = paused
                            _ = persist(updated)
                        }
                    }
                ))
                Button("编辑连接和凭据") { editor = .connection(connection) }
            }
            if let imported = connection.importedAuthorization {
                Section("原授权记录") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(imported.title).font(.headline)
                        ForEach(imported.fields, id: \.label) { field in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(field.label).font(.caption).foregroundStyle(.secondary)
                                Text(field.value).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            Section("Komo 执行许可") {
                Button("新增授权", systemImage: "plus") { editor = .grant(connection) }
                    .disabled(!connection.target.isComplete)
                if !connection.target.isComplete {
                    Text("补全连接信息后可新增授权。").foregroundStyle(.secondary)
                } else if grants.isEmpty {
                    Text("尚无执行许可").foregroundStyle(.secondary)
                }
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    ForEach(grants) { grant in
                        grantRow(grant, for: connection, now: context.date, hasCredential: hasCredential)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(!canEdit)
    }

    private func registeredValue(_ value: String) -> String {
        value.isEmpty ? "待登记" : value
    }

    private func grantRow(_ grant: PermitGrant, for connection: PermitConnection,
                          now: Date, hasCredential: Bool) -> some View {
        let status: String
        if grant.revokedAt != nil { status = "已撤销" }
        else if grant.targetRevision != connection.targetRevision { status = "目标已变更" }
        else if grant.expiresAt <= now { status = "已过期" }
        else if connection.paused { status = "连接已暂停" }
        else if !hasCredential { status = "待凭据" }
        else { status = "有效" }

        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(grant.route.isEmpty ? grant.operation.label : "\(grant.operation.label) \(grant.route)")
                    .fontWeight(.medium)
                Text(grant.purpose)
                if !grant.batch.isEmpty { Text("批次 \(grant.batch)") }
                Text("授权于 \(grant.grantedAt.formatted()) · \(grant.source)")
                    .foregroundStyle(.secondary)
                Text("有效至 \(grant.expiresAt.formatted())").foregroundStyle(.secondary)
                if let revokedAt = grant.revokedAt {
                    Text("撤销于 \(revokedAt.formatted())").foregroundStyle(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(status).foregroundStyle(.secondary)
                if grant.revokedAt == nil && grant.expiresAt > now && grant.targetRevision == connection.targetRevision {
                    Button("撤销授权", role: .destructive) { revoke(grant) }
                }
            }
        }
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

    private func revoke(_ grant: PermitGrant) {
        var updated = registry
        guard let index = updated.grants.firstIndex(where: { $0.id == grant.id }) else { return }
        updated.grants[index].revokedAt = .now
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
        selection = connection.id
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
