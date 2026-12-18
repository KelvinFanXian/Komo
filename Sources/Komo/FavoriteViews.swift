import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FavoriteStar: View {
    let selected: Bool
    let name: String
    let action: () -> Void

    var body: some View {
        let title = selected ? "取消收藏" : "收藏启动方式"
        Button(action: action) {
            Image(systemName: selected ? "star.fill" : "star")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(selected ? Palette.amber : Palette.ink.opacity(0.42))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverTip(title)
        .accessibilityLabel("\(title) · \(name)")
    }
}

struct StoppedFavoriteRow: View {
    @EnvironmentObject var store: MonitorStore
    let item: ServiceFavorite
    let remove: () -> Void

    var body: some View {
        let pending = store.starting.contains(item.id)
        let failure = store.failures[item.id]
        HStack(spacing: 14) {
            RuntimeLogo(runtime: ServiceRuntime(command: item.command), command: item.command)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(item.name).font(.headline).foregroundStyle(Palette.ink).lineLimit(1)
                    FavoriteStar(selected: true, name: item.name, action: remove).disabled(pending)
                    Text(pending ? "正在启动" : "已停止").font(.caption)
                        .foregroundStyle(pending ? Palette.teal : .secondary)
                    if item.managed {
                        Image(systemName: "checkmark.shield").font(.caption)
                            .foregroundStyle(Palette.indigo).hoverTip("启动时核验程序授权")
                    }
                }
                Text(failure ?? item.request.directory)
                    .font(.caption.monospaced())
                    .foregroundStyle(failure == nil ? Color.secondary : .red)
                    .lineLimit(failure == nil ? 1 : 2).truncationMode(.middle)
                    .help(failure ?? item.request.directory)
            }
            Spacer(minLength: 4)
            Text(item.ports.map(String.init).joined(separator: " · "))
                .font(.system(.subheadline, design: .monospaced, weight: .medium))
                .foregroundStyle(.secondary).lineLimit(1).help("上次监听的端口")
            if pending {
                ProgressView().controlSize(.small).frame(width: 32)
            } else {
                ActionIconButton(title: "启动 \(item.name)", symbol: "play.fill", tint: Palette.teal,
                                 tip: "按收藏的方式启动 · \(item.group.title)") {
                    Task { await store.start(item) }
                }
                .disabled(store.isStopping)
            }
        }
        .padding(.horizontal, 17).padding(.vertical, 11)
        .background(.white.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.ink.opacity(0.08)))
    }
}

// Old and externally launched processes have no reusable Komo request. Let the
// owner identify a connection once. Never infer one from the port or project name.
struct FavoriteSetup: View {
    @EnvironmentObject var store: MonitorStore
    let draft: FavoriteDraft
    @Environment(\.dismiss) private var dismiss
    @State private var mode = ""
    @State private var connections: [String: ConnectionKind] = [:]
    @State private var alias = ""
    @State private var binding = "dynamic"
    @State private var prefix = "KOMO_SOURCE"
    @State private var config: URL?
    @State private var error: String?
    @State private var expanded = false
    private var redis: Bool { draft.service.runtime == .redis }
    private var spring: Bool { draft.service.runtime == .java && connections[alias] == .postgresql }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label("收藏启动方式", systemImage: "star").font(.title3.bold())
            VStack(alignment: .leading, spacing: 5) {
                Text(draft.service.repositoryName).font(.headline)
                Text(draft.directory).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            }
            if redis {
                Button(config?.lastPathComponent ?? "选择项目内的 Redis 配置…") {
                    let panel = NSOpenPanel()
                    panel.directoryURL = URL(fileURLWithPath: draft.service.worktree)
                    panel.allowedContentTypes = [UTType(filenameExtension: "conf") ?? .data]
                    if panel.runModal() == .OK { config = panel.url }
                }
                Text("Redis 由项目自管。启动时只传配置文件路径。").font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("启动方式", selection: $mode) {
                    Text("请选择").tag("")
                    Text("使用 Komo 程序授权").tag("managed")
                    if !draft.requiresGrant {
                        Text("本机启动 · 不使用关系型数据库").tag("local")
                    }
                }
                .onAppear { if draft.requiresGrant { mode = "managed" } }
                .onChange(of: mode) {
                    error = nil
                    if mode == "managed" {
                        do {
                            let registry = try PermitFile.local.load()
                            for record in registry.connections where record.target.kind != .redis {
                                connections[record.alias] = record.target.kind
                            }
                            if connections.isEmpty { error = "请先在「连接许可」登记连接。" }
                        } catch { self.error = "无法读取已登记的连接。" }
                    }
                }
                if mode == "managed" {
                    Picker("连接", selection: $alias) {
                        Text("选择已登记的连接").tag("")
                        ForEach(connections.keys.sorted(), id: \.self) { Text($0).tag($0) }
                    }
                    if spring {
                        Picker("注入方式", selection: $binding) {
                            Text("Spring Boot · 动态主源 master").tag("dynamic")
                            Text("Spring Boot · 标准单源").tag("standard")
                            Text("环境变量").tag("env")
                        }
                    }
                    if !alias.isEmpty && (!spring || binding == "env") {
                        TextField("环境变量前缀", text: $prefix)
                    }
                    Text("多连接或自定义注入请通过 Komo 启动一次，再点星标自动收藏。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup("启动参数", isExpanded: $expanded) {
                    ScrollView {
                        Text(draft.arguments.joined(separator: "\n"))
                            .font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 106)
                }
            }
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("收藏") { save() }.keyboardShortcut(.defaultAction)
                    .disabled(redis ? config == nil : mode.isEmpty || (mode == "managed" && alias.isEmpty))
            }
        }
        .padding(22).frame(width: 460)
    }

    private func save() {
        guard !draft.requiresGrant || mode == "managed" else { return }
        var sources = [ProgramSource]()
        if mode == "managed" {
            guard let kind = connections[alias] else { return }
            if spring && binding != "env" {
                let spec = binding == "dynamic" ? SpringBinding(binding: .dynamic, name: "master", primary: true)
                    : SpringBinding(binding: .standard)
                sources = [ProgramSource(kind: kind, connection: alias, springBoot: spec)]
            } else {
                sources = [ProgramSource(kind: kind, connection: alias, envPrefix: prefix)]
            }
        }
        do {
            let args = draft.arguments + (config.map { [$0.path] } ?? [])
            let request = ProgramRequest(directory: draft.directory, sources: sources, command: args)
            try store.add(ServiceFavorite(service: draft.service, request: request))
            dismiss()
        } catch { self.error = MonitorStore.explanation(error) }
    }
}
