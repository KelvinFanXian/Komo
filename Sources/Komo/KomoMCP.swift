import CoreFoundation
import Darwin
import Foundation
import Synchronization

enum KomoMCP {
    // Clients may show only the selected tool description, without initialize.instructions.
    private static let route = "跨库全量对账、批量迁移等更适合脚本时，首次查写前先找工作区已有的固定脚本项目。适用就先用 program_check 预检全部关系型数据源。无适用项目才保守使用数据库 MCP，能力不足时停止并提示升级 Komo。禁止临时写脚本、按口令选路径或在拒绝后切换通道。"
    private static let registeredSource = "程序授权用 kind + connection + envPrefix 复用已登记的连接，不要求重填连接资料。PostgreSQL 的 Spring Boot 项目用 springBoot 对象，动态主源用 binding=dynamic、name=master、primary=true，标准单源用 binding=standard。不传 envPrefix 或 YAML。先核实代号、类型及程序接收的变量。仅支持旧配置的项目不自动切换，若需重复录入应说明适配缺口。"
    private static let preflight = "按 sources[].sourceIndex（从 0 开始）一次说明全部阻塞项。仅对 no_valid_grant 主动说明程序、原因、源角色、读写范围和账号权限风险，请用户在 Komo 核对口令及期限，缺少时创建「程序授权」。已有程序授权先核对，不重复授权。其他问题按原因停止。用户确认处理后按原请求复检。"
    private static let tool = "database_read"
    private static let probeTool = "database_probe"
    private static var probeSchema: [String: Any] {
        [
            "name": probeTool,
            "description": "仅在用户要求试连时按直接授权的读许可测试 MySQL 或受管 Redis。只返回连通性。已有适用固定脚本项目时用 program_check 预检全部关系型数据源，不用试连代替。",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "connection": ["type": "string", "description": "数据库连接代号"],
                    "purpose": ["type": "string", "description": "授权口令，用户未提供时填 check"]
                ],
                "required": ["connection"], "additionalProperties": false
            ],
            "annotations": ["readOnlyHint": true, "openWorldHint": true]
        ]
    }
    private static let protocols = ["2025-11-25", "2025-06-18", "2025-03-26"]
    private static var schema: [String: Any] {
        [
            "name": tool,
            "description": "\(route)直接授权按登记类型执行一条 PostgreSQL 或 SQL Server 只读 SELECT。优先在库内聚合。默认口令 check。最多 100 行，检查 truncated 并按稳定唯一键分页。SQL Server 限 dbo 基表显式列或指定 INFORMATION_SCHEMA 视图，每页独立读取。",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "connection": ["type": "string", "description": "Komo 登记的数据库连接代号"],
                    "purpose": ["type": "string", "description": "Komo 授权口令。原样传入用户提供的口令，未提供时传 check。"],
                    "sql": ["type": "string", "description": "一条只读 SELECT，可包含 WITH"],
                    "parameters": ["type": "array", "maxItems": 64, "description": "仅 SQL Server，@name 对应 name，值用文本或 null。",
                        "items": ["type": "object", "additionalProperties": false, "required": ["name","type","value"],
                            "properties": [
                                "name": ["type": "string"],
                                "type": ["type": "string", "enum": ["bigint","int","nvarchar","decimal","bit","date","datetime2","datetimeoffset"]] as [String: Any],
                                "value": ["type": ["string","null"]]
                            ] as [String: Any]] as [String: Any]] as [String: Any]
                ],
                "required": ["connection", "sql"],
                "additionalProperties": false
            ],
            "annotations": ["readOnlyHint": true, "openWorldHint": true]
        ]
    }

    private static func mutationSchema(write: Bool) -> [String: Any] {
        var properties: [String: Any] = [
            "connection": ["type": "string", "description": "Komo 连接代号"],
            "purpose": ["type": "string", "description": "授权口令，省略时用 check"],
            "sql": ["type": "string", "description": "单条 PostgreSQL 语句，最多 96 KiB。禁止多语句、子查询、RETURNING、事务命令或脚本。"]
        ]
        if write {
            properties["expectedRows"] = ["type": "integer", "minimum": 0,
                "description": "可选，实际影响行数不符时回滚"] as [String: Any]
        }
        return [
            "name": write ? "database_write" : "database_ddl",
            "description": write
                ? "\(route)仅在用户明确要求时按直接授权的写许可执行 PostgreSQL INSERT VALUES（含多行及 ON CONFLICT DO UPDATE SET 的 EXCLUDED 引用和等值条件保护）、带 WHERE 的 UPDATE 或 DELETE。返回 committed 和 affectedRows。结果不明禁止重试，拒绝后禁止转用程序。"
                : "\(route)按直接授权的 DDL 许可执行 PostgreSQL 建表、改表、删表、创建或删除索引、表列或索引注释和 ALTER SEQUENCE RESTART WITH 正整数。先核对序列避免回退。仅限明确授权的结构变更。结果不明禁止重试。",
            "inputSchema": ["type": "object", "properties": properties, "required": ["connection", "sql"],
                            "additionalProperties": false] as [String: Any],
            "annotations": ["readOnlyHint": false, "destructiveHint": true,
                            "idempotentHint": false, "openWorldHint": true]
        ]
    }

    private static func mutationInput(_ arguments: [String: Any], write: Bool) throws -> MutationRequest {
        var args = arguments
        var expected: Int?
        if let number = args.removeValue(forKey: "expectedRows") {
            guard write, let value = number as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  let rows = value as? Int, rows >= 0 else { throw DatabaseReadError("invalid_request") }
            expected = rows
        }
        guard var fields = args as? [String: String],
              let alias = fields.removeValue(forKey: "connection"), !alias.isEmpty,
              let sql = fields.removeValue(forKey: "sql") else { throw DatabaseReadError("invalid_request") }
        let operation: PermitOperation = write ? .write : .ddl
        let purpose = fields.removeValue(forKey: "purpose") ?? operation.defaultPurpose
        guard fields.isEmpty, !purpose.isEmpty else { throw DatabaseReadError("invalid_request") }
        return MutationRequest(connection: alias, purpose: purpose, operation: operation, sql: sql, expectedRows: expected)
    }

    private static let sessionID = UUID()
    private static let redisGuide = "程序中的所有 Redis 由项目自管，sources 和 access 不列 Redis，Komo 不核验、不注入 Redis 变量。仅用 Redis 时无需调用程序工具，按用户要求由项目自行启动。旧请求返回 launchLocally=true 表示 Komo 未启动进程。此规则不改变 Agent 直接访问 Redis 的许可要求。"
    private static let batchGuide = "按项目目录和关系型连接授权。directory 固定为可信项目根目录。项目内可执行文件、Python、Node、Ruby 和 java -jar 默认信任整个目录，跨会话复用，不逐文件申请。保留项目启动配置，可传 --spring.config.additional-location=file:./config/local.yml。预检不验证命令，invalid_project_scope 是启动范围问题，不要重办授权。独立运行指定唯一非敏感 idempotencyKey。回执不明先用 program_status 按键或 executionId 查询，再核对业务结果，禁止换键重跑。"

    private static func querySchema(_ name: String, _ description: String) -> [String: Any] {
        var props: [String: Any] = [:]
        var required = [String]()
        if name == "program_history" {
            props["limit"] = ["type": "integer", "minimum": 1, "maximum": 100] as [String: Any]
        } else {
            props["executionId"] = ["type": "string", "format": "uuid"]
            if name == "program_status" { props["idempotencyKey"] = ["type": "string"] }
            else { required = ["executionId"] }
        }
        return ["name": name, "description": description,
                "inputSchema": ["type": "object", "properties": props, "required": required,
                                "additionalProperties": false] as [String: Any],
                "annotations": ["readOnlyHint": name != "program_cancel", "destructiveHint": name == "program_cancel"]]
    }

    private static func programSchema(launch: Bool) -> [String: Any] {
        func field(_ hint: String) -> [String: String] { ["type": "string", "description": hint] }
        let source: [String: Any] = [
            "type": "object", "additionalProperties": false,
            "properties": [
                "kind": ["type": "string", "enum": ConnectionKind.allCases.filter { $0.operations.contains(.program) }.map(\.rawValue)],
                "springBoot": [
                    "type": "object", "additionalProperties": false, "required": ["binding"],
                    "description": "仅 PostgreSQL 登记连接。standard 单源，或 dynamic 各源小写字母数字且唯一，仅一个 primary=true。不传自定义 JDBC 参数。",
                    "properties": ["binding": ["type": "string", "enum": ["standard", "dynamic"]] as [String: Any],
                                   "name": ["type": "string", "pattern": "^[a-z][a-z0-9]{0,47}$"],
                                   "primary": ["type": "boolean"]]
                ] as [String: Any],
                "envPrefix": field("普通登记模式使用 KOMO_SOURCE 等，注入 _HOST、_PORT、_DATABASE、_USER、_PASSWORD。仅与 kind、connection、可选 purpose 同用，不传配置路径或值。"),
                "config": field("配置模式专用。工作目录内相对路径，支持静态 JSON、.env、properties 或简单 YAML"),
                "accountKey": field("账号字段名，嵌套键用点分隔。配置模式必填"),
                "passwordEnv": field("登记模式省略。配置模式受管数据源必须提供以 PASSWORD、PASS、PWD 或 SECRET 结尾的密码环境变量名"),
                "urlKey": field("不含账号和密码的数据库 URL 或 JDBC URL 字段名，与分项字段二选一"),
                "hostKey": field("主机字段名，分项方式必填"),
                "portKey": field("端口字段名，省略时用数据库默认端口"),
                "resourceKey": field("数据库名字段名，分项方式必填"),
                "connection": field("登记模式必填已确认的连接代号，须匹配类型。配置模式仅用于消除同目标歧义，仍须匹配完整目标"),
                "purpose": field("仅覆盖该数据源的程序授权口令")
            ] as [String: Any],
            "required": ["kind"],
            "oneOf": [
                ["required": ["config"]],
                ["required": ["connection", "envPrefix"]],
                ["required": ["connection", "springBoot"]]
            ] as [[String: Any]]
        ]
        var properties: [String: Any] = [
            "directory": field("项目工作目录绝对路径"),
            "purpose": field("程序授权口令，未提供时用 program"),
            "sources": ["type": "array", "minItems": 1, "maxItems": 16, "items": source] as [String: Any]
        ]
        if launch {
            properties["idempotencyKey"] = field("非敏感任务键，同键同请求只返回既有记录。")
            properties["access"] = ["type": "array", "items": ["type": "string", "enum": ["readOnly", "readWrite"]] as [String: Any],
                "description": "按 sources 顺序声明本项目用途，变化需确认。仅作范围提示，实际权限由数据库账号决定。"] as [String: Any]
            properties["command"] = ["type": "array", "items": ["type": "string"], "minItems": 1,
                "description": "第一个元素是可执行文件绝对路径，其余逐个传参数。不得传密码、连接信息、内联脚本或 shell 命令。"] as [String: Any]
        }
        return [
            "name": launch ? "program_run" : "program_check",
            "description": launch
                ? "仅在用户要求启动时运行已有本机项目。\(registeredSource)固定脚本项目须先通过 program_check，保持工作目录、全部关系型数据源和口令不变，传原 command。\(batchGuide)启动时独立核验。\(redisGuide)首次启动确认，每次核验后按声明注入变量，返回 PID 仅表示进程已创建，须核对就绪状态或本次任务的输出、范围和结果。禁止临时脚本、数据库客户端或绕过拒绝。"
                : "固定脚本项目先核实入口、环境、读写范围、密码注入和结果核对方式。\(registeredSource)预检全部关系型数据源，不传 command，不试连、不取密码、不启动。\(preflight)全部通过且用户要求启动才用 program_run，首次启动确认，每次启动都由 Komo 重新核验。\(redisGuide)",
            "inputSchema": ["type": "object", "additionalProperties": false, "properties": properties,
                            "required": launch ? ["directory", "sources", "command"] : ["directory", "sources"]] as [String: Any],
            "annotations": ["readOnlyHint": !launch, "destructiveHint": launch, "openWorldHint": launch]
        ]
    }

    static func run(arguments: ArraySlice<String>) -> Int32 {
        guard Array(arguments) == ["stdio"] else {
            FileHandle.standardError.write(Data("用法：Komo mcp stdio\n".utf8))
            return 64
        }
        let client = PermitServiceClient()
        let upgrade = MCPUpgrade()
        let pending = Mutex<[String: ReadCancellation]>([:])
        let output = DispatchQueue(label: "Komo.responses")
        let group = DispatchGroup()
        @Sendable func process(_ data: Data, ready: Bool, token: ReadCancellation) {
            if let response = respond(data, runQuery: { try client.databaseRead($0, cancellation: token) },
                                      probe: client.probe, upgradeReady: ready),
               var json = try? JSONSerialization.data(withJSONObject: response) {
                json.append(10)
                output.sync { FileHandle.standardOutput.write(json) }
            }
        }
        func key(_ id: Any?) -> String? {
            if let id = id as? String { return "s" + id }
            if let id = id as? NSNumber { return "n" + id.stringValue }
            return nil
        }
        // readLine normally buffers subsequent lines in libc. Those bytes would
        // be lost on exec, or leave poll waiting while a request is buffered.
        if upgrade != nil { setbuf(stdin, nil) }
        while upgrade == nil || MCPUpgrade.waitForInput() {
            let ready = pending.withLock { $0.isEmpty } ? (upgrade?.ready() ?? true) : true
            guard let line = readLine() else { break }
            let data = Data(line.utf8)
            let message = data.count <= 131_072 ? try? JSONSerialization.jsonObject(with: data) as? [String: Any] : nil
            let args = message?["params"] as? [String: Any]
            let token = ReadCancellation()
            if message?["method"] as? String == "notifications/cancelled", let id = key(args?["requestId"]) {
                pending.withLock { $0[id] }?.cancel()
            } else if message?["method"] as? String == "tools/call", [tool, "program_run"].contains(args?["name"] as? String ?? ""),
                      let id = key(message?["id"]) {
                guard pending.withLock({ items in
                    guard items.count < 4, items[id] == nil else { return false }
                    items[id] = token
                    return true
                }) else {
                    let error = failure(id: message?["id"] ?? NSNull(), code: -32000, message: "busy")
                    if let bytes = try? JSONSerialization.data(withJSONObject: error) {
                        output.sync { FileHandle.standardOutput.write(bytes + [10]) }
                    }
                    continue
                }
                DispatchQueue.global().async(group: group) {
                    process(data, ready: ready, token: token)
                    pending.withLock { $0[id] = nil }
                }
            } else {
                process(data, ready: ready, token: token)
            }
        }
        group.wait()
        return 0
    }

    static func respond(_ data: Data, runQuery: (ReadRequest) throws -> [String: Any],
                        probe: (String, String) throws -> [String: Any] = PermitServiceClient().probe,
                        mutate: (MutationRequest) throws -> [String: Any] = PermitServiceClient().mutate,
                        program: (ProgramRequest) throws -> [String: Any] = PermitServiceClient().program,
                        programQuery: (ProgramQuery) throws -> [String: Any] = PermitServiceClient().programQuery,
                        upgradeReady: Bool = true) -> [String: Any]? {
        guard data.count <= 131_072, let decoded = try? JSONSerialization.jsonObject(with: data) else {
            return failure(id: NSNull(), code: -32700, message: "Parse error")
        }
        guard let object = decoded as? [String: Any], object["jsonrpc"] as? String == "2.0",
              let method = object["method"] as? String else {
            return failure(id: NSNull(), code: -32600, message: "Invalid Request")
        }
        guard let id = object["id"] else { return nil }
        guard id is String || id is NSNumber else {
            return failure(id: NSNull(), code: -32600, message: "Invalid Request")
        }
        let parameters = object["params"] as? [String: Any]
        let result: [String: Any]
        switch method {
        case "initialize":
            let requested = parameters?["protocolVersion"] as? String
            let version = protocols.first { $0 == requested } ?? protocols[0]
            let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            result = [
                "protocolVersion": version, "capabilities": ["tools": [:]],
                "serverInfo": ["name": "Komo", "version": appVersion ?? "1.0.0"],
                "instructions": """
                    Komo 只管理数据库。Git、GitHub 和普通 API 调用不查 Komo，不索要许可或口令。
                    本机免密 Redis（仅 localhost、127.0.0.1、::1，排除代理和隧道）例外。Agent 可按用户要求直接免密访问，不查许可、不带认证、不跟随重定向。要求认证或目标不明时停止。
                    \(redisGuide)
                    Komo 只有直接授权和程序授权。普通查询和单次变更按直接授权用相应数据库工具。\(route)
                    查看项目 AGENTS.md、README 和固定入口。核实环境、实际读写范围、全部生效数据源、密码注入和结果核对方式。依赖旧凭据或目标不明的项目不适用，不擅自改造。先向用户说明选择理由。
                    \(registeredSource)只有配置模式才传相对配置路径、目标键名和密码变量名。不要猜测代号。项目未适配不代表缺许可。
                    固定项目需要独立的程序授权，已有读写许可不能替代。\(preflight)
                    以下规则适用于其他数据库。MySQL 和受管 Redis 仅在用户要求试连时用 database_probe，需要读许可。禁止用它执行查询。
                    PostgreSQL 和 SQL Server 只读使用 database_read，每页由桌面端独立核验。SQL Server 只支持当前库只读查询，可绑定 parameters，检查 truncated，按稳定键翻页，不共享快照。仅 PostgreSQL 写入使用 database_write，结构变更使用 database_ddl。三者独立授权，每次只传一条语句。只有 committed=true 才算提交成功。commit_unknown 或响应中断时停止并核对结果，不自动重试。
                    全部预检通过也不等于已获启动指令。仅在用户要求启动时用 program_run，核对本次输出与范围。使用原启动参数和预检时的全部关系型数据源。只核验用 program_check。不得传连接值或凭据，不可用于直接查库。混合项目仍须声明全部关系型数据源，首次启动由用户在 Komo 确认。相同程序和范围跨会话免弹窗，每次启动仍须回到 Komo 核验许可，取消、超时或结果不明时不要自动重试。
                    SQL Server 返回证书错误时停止并按 nextAction 引导用户在 Komo 核对。只有用户可在桌面端指定证书。不要请求证书、指纹或私钥，不换口令或自动重试。
                    \(batchGuide)
                    用户提供的口令原样传入 purpose。直接授权默认 check，程序授权默认 program。程序的实际权限由数据库账号决定。许可被拒绝或工具不可用时停止并说明原因。
                    收到 service_unavailable 时停止并请用户确认 Komo 正在运行。收到 mcp_update_failed 时停止并请用户检查应用安装是否完整。禁止直接读取登记文件、钥匙串或自行连接数据库。
                    其他数据库操作只可通过 Komo permit check 核对许可，未提供执行工具时停止。
                    数据库连接资料和凭据在本机使用，禁止在对话、项目文件或日志中披露。SQL 限于任务所需的业务字段。
                    """
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": [schema, probeSchema, mutationSchema(write: true), mutationSchema(write: false),
                                programSchema(launch: false), programSchema(launch: true),
                                querySchema("program_status", "用 executionId 或 idempotencyKey 二选一查询。Java 启动异常可查看脱敏分类 startupFailure，listener 仅代表端口监听证据，另核实应用健康。进程成功不代表数据已提交。"),
                                querySchema("program_history", "最近的执行记录，默认 20 条。只返回状态元数据。"),
                                querySchema("program_cancel", "仅按用户要求取消指定执行，运行中请求终止直接子进程。不会回滚已提交数据。")]]
        case "tools/call":
            guard let name = parameters?["name"] as? String,
                  let arguments = parameters?["arguments"] as? [String: Any] else {
                return failure(id: id, code: -32602, message: "Invalid tool or arguments")
            }
            do {
                guard upgradeReady else { throw DatabaseReadError("mcp_update_failed") }
                if name == "database_write" || name == "database_ddl" {
                    let input = try mutationInput(arguments, write: name == "database_write")
                    result = toolResult(try mutate(input), isError: false)
                } else if name == "program_check" || name == "program_run" {
                    let input = try JSONSerialization.data(withJSONObject: arguments)
                    var request = try ProgramRequest.decode(input, launch: name == "program_run")
                    if request.command != nil { request.sessionID = sessionID }
                    let reply = try program(request)
                    result = toolResult(reply, isError: reply["decision"] as? String != "allowed")
                } else if ["program_status", "program_history", "program_cancel"].contains(name) {
                    result = toolResult(try programQuery(ProgramQuery(tool: name, arguments: arguments)), isError: false)
                } else if name == tool {
                    let input = try ReadRequest(arguments)
                    do { result = toolResult(try runQuery(input), isError: false) }
                    catch let error as DatabaseReadError {
                        result = toolResult(["decision": error.code, "requestId": input.id.uuidString], isError: true)
                    }
                } else {
                    guard var args = arguments as? [String: String], let alias = args.removeValue(forKey: "connection") else {
                        return failure(id: id, code: -32602, message: "Invalid tool or arguments")
                    }
                    let purpose = args.removeValue(forKey: "purpose") ?? "check"
                    if name == probeTool && args.isEmpty {
                        result = toolResult(try probe(alias, purpose), isError: false)
                    } else {
                        return failure(id: id, code: -32602, message: "Invalid tool or arguments")
                    }
                }
            } catch let error as DatabaseReadError {
                result = toolResult(error.response, isError: true)
            } catch {
                result = toolResult(["decision": "query_failed"], isError: true)
            }
        default:
            return failure(id: id, code: -32601, message: "Method not found")
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func toolResult(_ payload: [String: Any], isError: Bool) -> [String: Any] {
        var object = payload
        if object["decision"] as? String == "idempotency_conflict" {
            object["nextAction"] = "停止。用原键查询 program_status，核对原业务结果，不要换键重试。"
        }
        if isError, let code = object["decision"] as? String,
           ["unsupported_statement", "unsupported_database"].contains(code) {
            object["nextAction"] = "停止并说明当前 MCP 不支持的操作。确需该能力时提示升级 Komo，不改用脚本或程序授权绕过。"
        } else if isError, object["decision"] as? String == "no_valid_grant", object["sources"] == nil {
            object["nextAction"] = "停止并核对本次操作对应的许可、口令和期限。禁止改换口令、执行通道或自动重试。"
        }
        if isError, let code = object["decision"] as? String, let hint = SQLServerRead.guidance[code] {
            object["nextAction"] = hint
        }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return [
            "content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]],
            "structuredContent": object,
            "isError": isError
        ]
    }

    private static func failure(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }
}
