import CryptoKit
import Foundation
import Synchronization
import XCTest
@testable import Komo

extension PermitFile {
    init(directory: URL) {
        let storage = Mutex<Data?>(nil)
        self.init(directory: directory, keys: RegistryKeyStore(
            read: { storage.withLock { $0 } },
            insert: { data in storage.withLock { $0 = data } },
            finishMigration: { key in storage.withLock { $0 = key } }
        ))
    }
}

final class RegistryVaultTests: XCTestCase {
    func testLegacyConversionAndNoPlaintextFallback() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PermitFile(directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let record = directory.appending(path: "registry.json")
        var registry = PermitRegistry()
        registry.connections = [PermitConnection(alias: "fixture-private", target: ConnectionTarget(kind: .mysql, address: "localhost", resource: "sample", account: "demo"))]
        registry.setAllPaused(true)
        let original = try JSONEncoder().encode(registry)
        XCTAssertTrue(FileManager.default.createFile(atPath: record.path, contents: original,
                                                      attributes: [.posixPermissions: 0o600]))
        XCTAssertThrowsError(try file.load())
        try file.prepare()
        let sealed = try Data(contentsOf: record)
        XCTAssertNil(sealed.range(of: Data("fixture-private".utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(PermitRegistry.self, from: sealed))
        try file.prepare()
        XCTAssertTrue(try file.load().allPaused)
        XCTAssertEqual(try file.load().connections.first?.id, registry.connections[0].id)

        let missingKey = PermitFile(directory: directory)
        XCTAssertThrowsError(try missingKey.prepare())
        XCTAssertThrowsError(try missingKey.load())
        XCTAssertNil(try missingKey.keys.read())
        var corrupted = sealed
        corrupted[corrupted.count - 1] ^= 1
        try corrupted.write(to: record)
        XCTAssertThrowsError(try file.prepare())
        XCTAssertThrowsError(try file.load())
        try original.write(to: record)
        XCTAssertThrowsError(try file.prepare())
        XCTAssertThrowsError(try file.load())
        XCTAssertEqual(try Data(contentsOf: record), original)
    }

    func testEncryptedLegacyRecordsAlsoPurgeRetiredConnections() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let file = PermitFile(directory: directory)
        let key = try file.keys.prepare(legacy: nil)
        let magic = Data("KomoVault1".utf8)
        let legacy = Data("""
            {"version":3,"connections":[{"id":"\(UUID().uuidString)","target":{"kind":"api"}}],"grants":[]}
            """.utf8)
        let box = try AES.GCM.seal(legacy, using: SymmetricKey(data: key), authenticating: magic)
        let record = directory.appending(path: "registry.json")
        let oldData = magic + (try XCTUnwrap(box.combined))
        XCTAssertTrue(FileManager.default.createFile(atPath: record.path, contents: oldData,
                                                     attributes: [.posixPermissions: 0o600]))
        try file.prepare()
        let migrated = try file.load()
        XCTAssertEqual(migrated.version, PermitRegistry.currentVersion)
        XCTAssertTrue(migrated.connections.isEmpty)
        XCTAssertNotEqual(try Data(contentsOf: record), oldData)
        XCTAssertEqual(try file.keys.read(), key)
    }

    func testInterruptedConversionResumesOnlyForOriginalData() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PermitFile(directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let record = directory.appending(path: "registry.json")
        let original = try JSONEncoder().encode(PermitRegistry())
        _ = try file.keys.prepare(legacy: original)
        XCTAssertTrue(FileManager.default.createFile(atPath: record.path, contents: original + Data([32]),
                                                      attributes: [.posixPermissions: 0o600]))
        XCTAssertThrowsError(try file.prepare())
        try original.write(to: record)
        let interrupted = PermitFile(directory: directory, keys: RegistryKeyStore(
            read: file.keys.read, insert: file.keys.insert, finishMigration: { _ in throw PermitStorageError.writeFailed }
        ))
        XCTAssertThrowsError(try interrupted.prepare())
        XCTAssertEqual(try Data(contentsOf: record), original)
        XCTAssertThrowsError(try file.load())
        try file.prepare()
        XCTAssertTrue(try file.load().connections.isEmpty)
    }
}
