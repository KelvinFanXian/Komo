import Darwin
import Foundation

enum KomoMCP {
    private static let tool = "database_read"
    private static let probeTool = "database_probe"
    private static var probeSchema: [String: Any] {
        [
            "name": probeTool,
            "description": "使用读许可测试 MySQL 或 Redis 连接，仅返回是否连通，不查询业务数据。",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "connection": ["type": "string", "description": "数据库连接代号"],
                    "purpose": ["type": "string", "description": "授权口令，用户未提供时填 check"]
                ],
                "required": ["connection", "purpose"], "additionalProperties": false
            ],
            "annotations": ["readOnlyHint": true, "openWorldHint": true]
        ]
    }
    private static let protocols = ["2025-11-25", "2025-06-18", "2025-03-26"]
    private static var schema: [String: Any] {
        [
            "name": tool,
            "description": "由运行中的 Komo 核验许可后执行一条 PostgreSQL 只读 SELECT。purpose 填授权口令。用户未提供口令时用 check 核验一次。结果最多 100 行。",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "connection": ["type": "string", "description": "Komo 登记的数据库连接代号"],
                    "purpose": ["type": "string", "description": "Komo 授权口令。原样传入用户提供的口令，未提供时传 check。"],
                    "sql": ["type": "string", "description": "一条只读 SELECT，可包含 WITH"]
                ],
                "required": ["connection", "purpose", "sql"],
                "additionalProperties": false
            ],
            "annotations": ["readOnlyHint": true, "openWorldHint": true]
        ]
    }

    static func run(arguments: ArraySlice<String>) -> Int32 {
        guard Array(arguments) == ["stdio"] else {
            FileHandle.standardError.write(Data("用法：Komo mcp stdio\n".utf8))
            return 64
        }
        let client = PermitServiceClient()
        let upgrade = MCPUpgrade()
        // readLine normally buffers subsequent lines in libc. Those bytes would
        // be lost on exec, or leave poll waiting while a request is buffered.
        if upgrade != nil { setbuf(stdin, nil) }
        while upgrade == nil || MCPUpgrade.waitForInput() {
            let ready = upgrade?.ready() ?? true
            guard let line = readLine() else { break }
            if let response = respond(Data(line.utf8), runQuery: client.databaseRead,
                                      probe: client.probe, upgradeReady: ready),
               var json = try? JSONSerialization.data(withJSONObject: response) {
                json.append(10)
                FileHandle.standardOutput.write(json)
            }
        }
        return 0
    }

    static func respond(_ data: Data, runQuery: (String, String, String) throws -> [String: Any],
                        probe: (String, String) throws -> [String: Any] = PermitServiceClient().probe,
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
                    MySQL 和 Redis 仅在用户要求试连时用 database_probe，需要读许可。禁止用它执行查询。
                    数据库访问先由运行中的本机 Komo 核验许可。PostgreSQL 只读使用 database_read。
                    用户提供的口令原样传入 purpose，未提供时用 check 核验一次。许可被拒绝或工具不可用时停止并说明原因。
                    收到 service_unavailable 时停止并请用户确认 Komo 正在运行。收到 mcp_update_failed 时停止并请用户检查应用安装是否完整。禁止直接读取登记文件、钥匙串或自行连接数据库。
                    其他数据库操作只可通过 Komo permit check 核对许可，未提供执行工具时停止。
                    数据库连接资料和凭据在本机使用，禁止在对话、项目文件或日志中披露。SQL 限于任务所需的业务字段。
                    """
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": [schema, probeSchema]]
        case "tools/call":
            guard let name = parameters?["name"] as? String,
                  let arguments = parameters?["arguments"] as? [String: String],
                  let alias = arguments["connection"], let purpose = arguments["purpose"] else {
                return failure(id: id, code: -32602, message: "Invalid tool or arguments")
            }
            do {
                guard upgradeReady else { throw DatabaseReadError("mcp_update_failed") }
                if name == probeTool && arguments.count == 2 {
                    result = toolResult(try probe(alias, purpose), isError: false)
                } else if name == tool && arguments.count == 3, let sql = arguments["sql"] {
                    result = toolResult(try runQuery(alias, purpose, sql), isError: false)
                } else {
                    return failure(id: id, code: -32602, message: "Invalid tool or arguments")
                }
            } catch let error as DatabaseReadError {
                result = toolResult(["decision": error.code], isError: true)
            } catch {
                result = toolResult(["decision": "query_failed"], isError: true)
            }
        default:
            return failure(id: id, code: -32601, message: "Method not found")
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func toolResult(_ object: [String: Any], isError: Bool) -> [String: Any] {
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
