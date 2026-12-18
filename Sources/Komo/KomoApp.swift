import AppKit
import Darwin
import SwiftUI

private struct SearchFieldFocusKey: FocusedValueKey {
    typealias Value = () -> Void
}

private struct FavoritesKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var toggleFavorites: (() -> Void)? {
        get { self[FavoritesKey.self] }
        set { self[FavoritesKey.self] = newValue }
    }

    var focusSearchField: (() -> Void)? {
        get { self[SearchFieldFocusKey.self] }
        set { self[SearchFieldFocusKey.self] = newValue }
    }
}

struct FavoriteFilterCommand: View {
    let toggle: (() -> Void)?
    var body: some View {
        if let toggle {
            Button("切换收藏筛选", action: toggle)
                .keyboardShortcut("f", modifiers: [.command, .shift])
        } else {
            Button("切换收藏筛选") {}.disabled(true)
        }
    }
}

private struct SearchCommands: Commands {
    let isServiceSelected: Bool
    @FocusedValue(\.toggleFavorites) private var toggleFavorites
    @FocusedValue(\.focusSearchField) private var focusSearchField

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Button("搜索服务") { focusSearchField?() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!isServiceSelected || focusSearchField == nil)
            FavoriteFilterCommand(toggle: isServiceSelected ? toggleFavorites : nil)
        }
    }
}

@main
enum KomoEntry {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        if Array(arguments) == ["database", "read"] {
            do {
                var data = Data()
                while data.count <= 131_072,
                      let chunk = try FileHandle.standardInput.read(upToCount: 8192), !chunk.isEmpty {
                    data.append(chunk)
                }
                guard data.count <= 131_072, let args = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { throw DatabaseReadError("invalid_request") }
                let result = try PermitServiceClient().databaseRead(ReadRequest(args))
                FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result) + [10])
                exit(0)
            } catch {
                let code = (error as? DatabaseReadError)?.code ?? "invalid_request"
                print(String(decoding: try! JSONEncoder().encode(["decision": code]), as: UTF8.self))
                exit(1)
            }
        }
        if arguments.first == "permit" {
            exit(PermitCommand.run(arguments: arguments.dropFirst()))
        }
        if arguments.first == "program" {
            exit(ProgramCommand.run(arguments: arguments.dropFirst()))
        }
        if arguments.first == "mcp" {
            exit(KomoMCP.run(arguments: arguments.dropFirst()))
        }
        // Only the desktop service loads database drivers. Ignore inherited connection overrides.
        for name in ProcessInfo.processInfo.environment.keys where name.hasPrefix("PG") || name.hasPrefix("MYSQL_") {
            unsetenv(name)
        }
        KomoApp.main()
    }
}

enum MonitorModule: Hashable {
    case services, permissions

    var title: String {
        switch self {
        case .services: "开发服务"
        case .permissions: "连接许可"
        }
    }

    var symbol: String {
        switch self {
        case .services: "terminal"
        case .permissions: "lock.shield"
        }
    }
}

@MainActor
private final class KomoDelegate: NSObject, NSApplicationDelegate {
    private var service: PermitService?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try PermitFile.local.prepare()
            service = try PermitService()
        } catch {
            let alert = NSAlert()
            alert.messageText = "连接许可服务未启动"
            alert.informativeText = "请检查本机钥匙串、许可登记和其他运行中的 Komo 实例，然后重新打开。服务不可用时，Agent 无法通过许可检查。"
            alert.runModal()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        service = nil
    }
}

// MenuBarExtra and the main scene can each be the key window. Track the
// hosting views explicitly so a menu click never raises a panel or tooltip.
@MainActor
final class WindowReference {
    weak var anchor: NSView?
    var window: NSWindow? { anchor?.window }

    func bringForward() {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.attachedSheet?.makeKey()
    }
}

struct WindowAnchor: NSViewRepresentable {
    let reference: WindowReference

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        reference.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        reference.anchor = view
    }
}

struct KomoApp: App {
    @NSApplicationDelegateAdaptor(KomoDelegate.self) private var delegate
    @StateObject private var store = MonitorStore()
    @State private var module: MonitorModule = .services
    @State private var mainWindow = WindowReference()

    var body: some Scene {
        Window("Komo · Agent 开发监控", id: "main") {
            TabView(selection: $module) {
                Tab(MonitorModule.services.title, systemImage: MonitorModule.services.symbol, value: .services) {
                    DashboardView()
                }
                Tab(MonitorModule.permissions.title, systemImage: MonitorModule.permissions.symbol, value: .permissions) {
                    ConnectionPermitView()
                }
            }
            .environmentObject(store)
            .frame(minWidth: 760, minHeight: 540)
            .background(WindowAnchor(reference: mainWindow))
        }
        .defaultSize(width: 980, height: 690)
        .commands {
            CommandGroup(before: .toolbar) {
                Button(MonitorModule.services.title) { module = .services }
                    .keyboardShortcut("1", modifiers: .command)
                Button(MonitorModule.permissions.title) { module = .permissions }
                    .keyboardShortcut("2", modifiers: .command)
                Divider()
            }
            SearchCommands(isServiceSelected: module == .services)
            CommandGroup(after: .toolbar) {
                Button("刷新服务") { Task { await store.refresh() } }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(module != .services)
            }
        }

        MenuBarExtra("Komo", systemImage: "eye") {
            MenuPanelView(module: $module, mainWindow: mainWindow)
                .environmentObject(store)
        }
        .menuBarExtraStyle(.window)
    }
}
