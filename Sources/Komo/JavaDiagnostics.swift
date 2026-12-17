import Foundation

// Only enum values cross the process boundary. No log excerpts in history or MCP.
enum JavaFailure: String, Codable, Sendable {
    case port, configuration, database, authentication, certificate, dependency, runtime, startup

    var hint: String {
        switch self {
        case .port: "端口被占用。先核对已有进程，不要重复启动。"
        case .configuration: "Spring 配置加载或绑定失败。核对配置文件和生效环境。"
        case .database: "数据库连接失败。核对服务连通性与数据源绑定。"
        case .authentication: "数据库认证失败。请在 Komo 核对登记凭据。"
        case .certificate: "TLS 校验失败。核对项目的证书和驱动设置。"
        case .dependency: "缺少 Java 类或依赖。核对构建产物。"
        case .runtime: "JDK 与构建产物不兼容。核对 Java 版本。"
        case .startup: "应用启动失败。请在本机核对项目日志。"
        }
    }
}

final class JavaDiagnostics: @unchecked Sendable {
    private let pipe = Pipe()
    private let completed = DispatchGroup()
    private let lock = NSLock()
    private var failure: JavaFailure?

    init(_ child: Process) {
        child.standardOutput = pipe
        child.standardError = pipe
        completed.enter()
    }

    // Drain continuously, even after startup. Child processes may keep the pipe open.
    func drain() {
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { completed.leave() }
            var suffix = Data()
            var remaining = 2_097_152
            while let bytes = try? pipe.fileHandleForReading.read(upToCount: 16384), !bytes.isEmpty {
                guard remaining > 0 else { continue }
                remaining -= bytes.count
                suffix.append(bytes)
                let text = String(decoding: suffix, as: UTF8.self).lowercased()
                suffix = suffix.suffix(128)
                let category: JavaFailure?
                if text.contains("portinuseexception") || text.contains("address already in use") { category = .port }
                else if text.contains("password authentication failed") || text.contains("sqlstate: 28p01") { category = .authentication }
                else if text.contains("sslhandshakeexception") || text.contains("pkix path building failed") { category = .certificate }
                else if text.contains("unsupportedclassversionerror") { category = .runtime }
                else if text.contains("classnotfoundexception") || text.contains("noclassdeffounderror") { category = .dependency }
                else if text.contains("configdatalocationnotfoundexception") || text.contains("failed to bind properties") ||
                            text.contains("configdataresourcenotfoundexception") || text.contains("could not resolve placeholder") {
                    category = .configuration
                } else if text.contains("cannotgetjdbcconnectionexception") || text.contains("psqlexception") ||
                            text.contains("failed to initialize pool") { category = .database }
                else if text.contains("application run failed") || text.contains("application failed to start") { category = .startup }
                else { category = nil }
                if let category {
                    lock.withLock {
                        if failure == nil || failure == .startup || failure == .database && category != .startup {
                            failure = category
                        }
                    }
                }
            }
        }
    }

    func finish() -> JavaFailure? {
        _ = completed.wait(timeout: .now() + 0.3)
        return lock.withLock { failure }
    }
}
