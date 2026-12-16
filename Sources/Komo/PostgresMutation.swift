import Foundation

/// Recognize a bounded subset of PostgreSQL syntax before accessing the keychain.
/// Only the desktop process makes this decision. The server still parses the
/// statement via PQexecParams and its command tag must match before commit.
struct PostgresMutation {
    let command: String
    let operation: PermitOperation

    init(sql: String, operation: PermitOperation) throws {
        guard !sql.isEmpty, sql.utf8.count <= 98_304, !sql.utf8.contains(0) else {
            throw DatabaseReadError("invalid_query")
        }
        var parser = try Parser(sql)
        switch operation {
        case .write: command = try parser.write()
        case .ddl: command = try parser.ddl()
        default: throw DatabaseReadError("wrong_operation")
        }
        _ = parser.take(";")
        guard parser.done else { throw DatabaseReadError("unsupported_statement") }
        self.operation = operation
    }

    private struct Parser {
        private let tokens: [String]
        private var index = 0
        private let invalid = DatabaseReadError("unsupported_statement")
        var done: Bool { index == tokens.count }
        private var next: String { done ? "" : tokens[index] }

        // Quoted values and identifiers are opaque. Reject escape strings, dollar
        // quoting, comments and unsupported operators instead of guessing intent.
        init(_ sql: String) throws {
            let bytes = Array(sql.utf8)
            var i = 0
            var result: [String] = []
            func letter(_ c: UInt8) -> Bool { (65...90).contains(c) || (97...122).contains(c) || c == 95 }
            func digit(_ c: UInt8) -> Bool { (48...57).contains(c) }
            while i < bytes.count {
                let start = i
                let c = bytes[i]
                i += 1
                if [9, 10, 13, 32].contains(c) { continue }
                if c == 39 || c == 34 {
                    while true {
                        guard i < bytes.count else { throw invalid }
                        i += 1
                        if bytes[i - 1] != c { continue }
                        if i == bytes.count || bytes[i] != c { break }
                        i += 1
                    }
                    result.append(c == 39 ? "'" : "\"")
                } else if letter(c) {
                    while i < bytes.count && (letter(bytes[i]) || digit(bytes[i])) { i += 1 }
                    result.append(String(decoding: bytes[start..<i], as: UTF8.self).uppercased())
                } else if digit(c) {
                    while i < bytes.count && digit(bytes[i]) { i += 1 }
                    result.append("#" + String(decoding: bytes[start..<i], as: UTF8.self))
                } else {
                    guard "(),.;=<>!+-".utf8.contains(c) else { throw invalid }
                    if i < bytes.count {
                        let pair = String(decoding: bytes[start...i], as: UTF8.self)
                        if pair == "--" { throw invalid }
                        if ["<>", "<=", ">=", "!="].contains(pair) { i += 1 }
                    }
                    result.append(String(decoding: bytes[start..<i], as: UTF8.self))
                }
            }
            tokens = result
        }

        mutating func take(_ token: String) -> Bool {
            guard !done, (token == "#" ? next.hasPrefix("#") : next == token) else { return false }
            index += 1
            return true
        }

        private mutating func require(_ token: String) throws {
            guard take(token) else { throw invalid }
        }

        private mutating func positiveInteger() throws {
            guard next.hasPrefix("#"), next.dropFirst().contains(where: { $0 != "0" }) else { throw invalid }
            index += 1
        }

        private mutating func name() throws {
            guard next == "\"" || next.first?.isLetter == true || next.hasPrefix("_") else { throw invalid }
            index += 1
        }

        private mutating func qualifiedName() throws {
            try name()
            if take(".") { try name() }
        }

        private mutating func names() throws {
            try require("(")
            repeat { try name() } while take(",")
            try require(")")
        }

        private mutating func value(excluded: Bool = false) throws {
            if take("'") || take("NULL") || take("TRUE") || take("FALSE") || take("DEFAULT")
                || take("CURRENT_TIMESTAMP") || take("CURRENT_DATE") { return }
            if take("NOW") { try require("("); try require(")"); return }
            if excluded && take("EXCLUDED") { try require("."); try name(); return }
            _ = take("-") || take("+")
            try require("#")
            if take(".") { try require("#") }
        }

        private mutating func assignments(excluded: Bool = false) throws {
            try require("SET")
            repeat { try name(); try require("="); try value(excluded: excluded) } while take(",")
        }

        private mutating func predicate(depth: Int = 0) throws {
            guard depth < 32 else { throw invalid }
            repeat {
                if take("(") {
                    try predicate(depth: depth + 1)
                    try require(")")
                } else {
                    // Require a column on the left, excluding SQL constants such as TRUE = TRUE.
                    guard !["TRUE", "FALSE", "NULL", "CURRENT_DATE", "CURRENT_TIMESTAMP", "CURRENT_TIME",
                            "CURRENT_USER", "SESSION_USER", "CURRENT_ROLE", "CURRENT_CATALOG", "CURRENT_SCHEMA",
                            "USER", "LOCALTIME", "LOCALTIMESTAMP"].contains(next) else { throw invalid }
                    try qualifiedName()
                    if take("IS") { _ = take("NOT"); try require("NULL") }
                    else if take("IN") {
                        try require("(")
                        repeat { try value() } while take(",")
                        try require(")")
                    } else {
                        guard ["=", "<>", "!=", "<", ">", "<=", ">="].contains(next) else { throw invalid }
                        index += 1
                        try value()
                    }
                }
            } while take("AND") || take("OR")
        }

        mutating func write() throws -> String {
            let command = next
            if take("INSERT") {
                try require("INTO")
                try qualifiedName()
                let targetTable = tokens[index - 1]
                if next == "(" { try names() }
                try require("VALUES")
                repeat {
                    try require("(")
                    repeat { try value() } while take(",")
                    try require(")")
                } while take(",")
                if take("ON") {
                    try require("CONFLICT")
                    if next == "(" { try names() }
                    else if take("ON") { try require("CONSTRAINT"); try name() }
                    try require("DO")
                    if !take("NOTHING") {
                        try require("UPDATE")
                        try assignments(excluded: true)
                        if take("WHERE") { try conflictGuard(targetTable: targetTable) }
                    }
                }
            } else {
                if take("UPDATE") { try qualifiedName(); try assignments() }
                else if take("DELETE") { try require("FROM"); try qualifiedName() }
                else { throw invalid }
                guard take("WHERE") else { throw DatabaseReadError("where_required") }
                try predicate()
            }
            return command
        }

        // Keep the guard tied to the INSERT target and the proposed row. General
        // UPDATE predicates remain restricted to literal comparisons.
        private mutating func conflictGuard(targetTable: String) throws {
            guard targetTable != "\"" else { throw invalid }
            repeat {
                try require(targetTable)
                try require(".")
                try name()
                try require("=")
                try require("EXCLUDED")
                try require(".")
                try name()
            } while take("AND")
        }

        private mutating func columnType() throws {
            let type = next
            guard ["SMALLINT", "INT", "INT2", "INT4", "INT8", "INTEGER", "BIGINT", "SERIAL", "BIGSERIAL",
                   "BOOLEAN", "BOOL", "NUMERIC", "DECIMAL", "REAL", "DOUBLE", "TEXT", "VARCHAR", "CHAR",
                   "DATE", "TIME", "TIMESTAMP", "TIMESTAMPTZ", "UUID", "JSON", "JSONB", "BYTEA"].contains(type)
            else { throw invalid }
            index += 1
            if type == "DOUBLE" { try require("PRECISION") }
            if take("(") {
                try require("#")
                if take(",") { try require("#") }
                try require(")")
            }
            if take("WITH") || take("WITHOUT") { try require("TIME"); try require("ZONE") }
        }

        private mutating func definition() throws {
            if take("CONSTRAINT") { try name() }
            if take("PRIMARY") { try require("KEY"); try names(); return }
            if take("UNIQUE") { try names(); return }
            if take("FOREIGN") {
                try require("KEY"); try names(); try require("REFERENCES"); try qualifiedName(); try names()
                return
            }
            try name()
            try columnType()
            while !done {
                if take("NOT") { try require("NULL") }
                else if take("DEFAULT") { try value() }
                else if take("PRIMARY") { try require("KEY") }
                else if take("REFERENCES") { try qualifiedName(); try names() }
                else if !take("UNIQUE") && !take("NULL") { break }
            }
        }

        private mutating func ifExists(negated: Bool = false) throws {
            if take("IF") {
                if negated { try require("NOT") }
                try require("EXISTS")
            }
        }

        private mutating func alteration() throws {
            if take("ADD") {
                _ = take("COLUMN")
                try ifExists(negated: true)
                try definition()
            } else if take("DROP") {
                if !take("CONSTRAINT") { _ = take("COLUMN") }
                try ifExists()
                try name()
            } else if take("RENAME") {
                if !take("TO") { _ = take("COLUMN"); try name(); try require("TO") }
                try name()
            } else if take("ALTER") {
                _ = take("COLUMN")
                try name()
                if take("TYPE") { try columnType() }
                else {
                    let setting = take("SET")
                    if !setting { try require("DROP") }
                    if take("DEFAULT") { if setting { try value() } }
                    else { try require("NOT"); try require("NULL") }
                }
            } else { throw invalid }
        }

        mutating func ddl() throws -> String {
            if take("CREATE") {
                if take("TABLE") {
                    try ifExists(negated: true); try qualifiedName(); try require("(")
                    repeat { try definition() } while take(",")
                    try require(")")
                    return "CREATE TABLE"
                }
                _ = take("UNIQUE")
                try require("INDEX"); try ifExists(negated: true); try name()
                try require("ON"); try qualifiedName(); try names()
                return "CREATE INDEX"
            }
            if take("ALTER") {
                if take("SEQUENCE") {
                    try qualifiedName()
                    try require("RESTART")
                    try require("WITH")
                    try positiveInteger()
                    return "ALTER SEQUENCE"
                }
                try require("TABLE"); try ifExists(); try qualifiedName()
                repeat { try alteration() } while take(",")
                return "ALTER TABLE"
            }
            if take("DROP") {
                let type = next
                guard take("TABLE") || take("INDEX") else { throw invalid }
                try ifExists(); try qualifiedName()
                return "DROP " + type
            }
            if take("COMMENT") {
                try require("ON")
                let column = take("COLUMN")
                guard column || take("TABLE") || take("INDEX") else { throw invalid }
                try qualifiedName()
                if column && take(".") { try name() }
                try require("IS")
                guard take("'") || take("NULL") else { throw invalid }
                return "COMMENT"
            }
            throw invalid
        }
    }
}
