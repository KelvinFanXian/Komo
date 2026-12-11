import Darwin
import Foundation

enum KomoMCP {
    private static let tool = "database_read"
    private static let protocols = ["2025-11-25", "2025-06-18", "2025-03-26"]
    private static var schema: [String: Any] {
        [
            "name": tool,
            "description": "在本机 Komo 检查许可后执行一条 PostgreSQL 只读 SELECT。purpose 使用覆盖本次任务的 Komo 登记用途代码原值。最多返回 100 行。工具在本机获取连接资料和凭据。",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "connection": ["type": "string", "description": "Komo 登记的数据库连接代号"],
                    "purpose": ["type": "string", "description": "Komo 已登记且覆盖本次任务的用途代码"],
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
                "instructions": "数据库只读操作使用 database_read。先确认 Komo 授权覆盖本次任务并传入其已登记的用途代码。请将 SQL 限于任务所需业务字段，禁止查询或披露连接资料、密码与其他凭据。"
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
