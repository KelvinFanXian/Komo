import Foundation
import XCTest
@testable import Komo

final class DiagnosticLogTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString, isDirectory: true)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testRecordsOnlySafeFieldsWithBoundedRetentionAndPrivatePermissions() throws {
        let log = DiagnosticLog(directory: root.appending(path: "diagnostics", directoryHint: .isDirectory))
        let privateText = "secret_business_value"
        for _ in 0..<302 {
            try log.record(DiagnosticEntry(action: .databaseWrite, decision: privateText,
                                           durationMilliseconds: 12,
                                           hint: .classify("UPDATE items SET label='CASE' WHERE id=1")))
        }
        let entries = try log.recent()
        XCTAssertEqual(entries.count, 300)
        XCTAssertTrue(entries.allSatisfy { $0.decision == "other_error" && $0.hint == .other })
        let file = log.directory.appending(path: "events.json")
        let contents = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(contents.contains(privateText))
        XCTAssertFalse(contents.contains("items"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: log.directory.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        try log.clear()
        XCTAssertTrue(try log.recent().isEmpty)
    }

    func testDesktopServiceRecordsUnsupportedStatementWithoutRequestData() throws {
        let log = DiagnosticLog(directory: root.appending(path: "diagnostics", directoryHint: .isDirectory))
        let client = PermitServiceClient(directory: root.appending(path: "service").path)
        let service = try PermitService(directory: client.directory,
            check: { _ in .allowed },
            mutate: { _ in throw DatabaseReadError("unsupported_statement") },
            diagnostics: log)
        _ = service
        let sql = "INSERT INTO product_info(id, name) VALUES (1, 'private_marker') ON CONFLICT (id) DO UPDATE SET name=EXCLUDED.name WHERE product_info.id=EXCLUDED.id"
        let request = MutationRequest(connection: "private_alias", purpose: "private_purpose",
                                      operation: .write, sql: sql)
        XCTAssertThrowsError(try client.mutate(request)) {
            XCTAssertEqual(($0 as? DatabaseReadError)?.code, "unsupported_statement")
        }
        let entry = try XCTUnwrap(log.recent().first)
        XCTAssertEqual(entry.action, .databaseWrite)
        XCTAssertEqual(entry.decision, "unsupported_statement")
        XCTAssertEqual(entry.hint, .upsertGuard)
        let contents = try String(contentsOf: log.directory.appending(path: "events.json"), encoding: .utf8)
        for privateValue in ["product_info", "private_marker", "private_alias", "private_purpose"] {
            XCTAssertFalse(contents.contains(privateValue))
        }
    }
}
