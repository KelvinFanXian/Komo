import Darwin
import Foundation

enum KomoMCP {
    private static let tool = "database_read"
    private static let protocols = ["2025-11-25", "2025-06-18", "2025-03-26"]
    private static var schema: [String: Any] {
        [
            "name": tool,
            "description": "在本机 Komo 核验许可后执行一条 PostgreSQL 只读 SELECT。purpose 填授权口令。用户未提供口令时用 check 核验一次。结果最多 100 行。",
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
        // Connection routing and authentication must come only from Komo's local registration.
        for name in ProcessInfo.processInfo.environment.keys where name.hasPrefix("PG") {
            unsetenv(name)
        }
        let database = DatabaseRead()
        while let line = readLine() {
            if let response = respond(Data(line.utf8), database: database),
               var json = try? JSONSerialization.data(withJSONObject: response) {
                json.append(10)
                FileHandle.standardOutput.write(json)
            }
        }
        return 0
    }

    static func respond(_ data: Data, database: DatabaseRead) -> [String: Any]? {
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
            result = [
                "protocolVersion": version, "capabilities": ["tools": [:]],
                "serverInfo": ["name": "Komo", "version": "1.0.0"],
                "instructions": """
                    数据库访问先由本机 Komo 核验许可。PostgreSQL 只读使用 database_read。
                    用户提供的口令原样传入 purpose，未提供时用 check 核验一次。许可被拒绝或工具不可用时停止并说明原因。
                    其他数据库操作每次执行前调用 Komo permit check，按连接代号、操作和口令检查有效授权。
                    数据库连接资料和凭据在本机使用，禁止在对话、项目文件或日志中披露。SQL 限于任务所需的业务字段。
                    """
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": [schema]]
        case "tools/call":
            guard parameters?["name"] as? String == tool,
                  let arguments = parameters?["arguments"] as? [String: String],
                  Set(arguments.keys) == ["connection", "purpose", "sql"],
                  let alias = arguments["connection"], let purpose = arguments["purpose"], let sql = arguments["sql"] else {
                return failure(id: id, code: -32602, message: "Invalid tool or arguments")
            }
            do {
                result = toolResult(try database.run(connection: alias, purpose: purpose, sql: sql), isError: false)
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
