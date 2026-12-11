import Darwin
import SwiftUI

private struct SearchFieldFocusKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var focusSearchField: (() -> Void)? {
        get { self[SearchFieldFocusKey.self] }
        set { self[SearchFieldFocusKey.self] = newValue }
    }
}

private struct SearchCommands: Commands {
    let isServiceSelected: Bool
    @FocusedValue(\.focusSearchField) private var focusSearchField

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Button("搜索服务") { focusSearchField?() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!isServiceSelected || focusSearchField == nil)
        }
    }
}

@main
enum KomoEntry {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        if arguments.first == "permit" {
            exit(PermitCommand.run(arguments: arguments.dropFirst()))
        }
        if arguments.first == "mcp" {
            exit(KomoMCP.run(arguments: arguments.dropFirst()))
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

struct KomoApp: App {
    @StateObject private var store = MonitorStore()
    @State private var module: MonitorModule = .services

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
        }
        .defaultSize(width: 980, height: 690)
        .commands {
            SearchCommands(isServiceSelected: module == .services)
            CommandGroup(after: .toolbar) {
                Button("刷新服务") { Task { await store.refresh() } }
                    .keyboardShortcut("r", modifiers: .command)
            }
        }

        MenuBarExtra("Komo", systemImage: "eye") {
            MenuPanelView(module: $module)
                .environmentObject(store)
        }
        .menuBarExtraStyle(.window)
    }
}
