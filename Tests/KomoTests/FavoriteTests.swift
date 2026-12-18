import Darwin
import SwiftUI
import XCTest
@testable import Komo

final class FavoriteTests: XCTestCase {
    private func project() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir.appending(path: ".git"), withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        try "ref: refs/heads/sample\n".write(to: dir.appending(path: ".git/HEAD"), atomically: true, encoding: .utf8)
        return dir
    }

    private func sample(_ root: URL) -> MonitoredService {
        MonitoredService(pid: 45, command: "ruby", userID: geteuid(), worktree: root.resolvingSymlinksInPath().path,
                         branch: "sample", ports: [53712], addresses: [])
    }

    @MainActor
    func testFilterKeyDispatch() throws {
        _ = NSApplication.shared
        var count = 0
        let menu = NSHostingMenu(rootView: FavoriteFilterCommand(toggle: { count += 1 }))
        menu.update()
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
            timestamp: 0, windowNumber: 0, context: nil, characters: "f", charactersIgnoringModifiers: "f",
            isARepeat: false, keyCode: 3))
        XCTAssertTrue(menu.performKeyEquivalent(with: event))
        XCTAssertEqual(count, 1)
        let disabled = NSHostingMenu(rootView: FavoriteFilterCommand(toggle: nil))
        disabled.update()
        XCTAssertFalse(disabled.performKeyEquivalent(with: event))
    }

    func testArgvBoundariesAndSecretExclusion() throws {
        let bytes = withUnsafeBytes(of: Int32(3)) { Array($0) } +
            Array("/bin/example\0\0example\0a file.rb\0--port=1234\0PASSWORD=excluded\0".utf8)
        XCTAssertEqual(try FavoriteDraft.argumentsOnly(bytes[...], redis: false),
                       ["/bin/example","a file.rb","--port=1234"])
        XCTAssertEqual(try FavoriteDraft.argumentsOnly(bytes[...], redis: true), ["/bin/example"])
        for arg in ["--password=x","--token","--api-key=x","-Ddb.password=value","--requirepass",
                    "--masterauth","https://example.invalid","--exec","-c","-e","--pwd=x"] {
            XCTAssertFalse(ServiceFavorite.safe(["/bin/example", arg]))
        }
    }

    @MainActor
    func testSaveReloadLayoutAndRemove() throws {
        let root = try project()
        let file = PermitFile(directory: root.appending(path: "vault"))
        let service = sample(root)
        let request = ProgramRequest(directory: root.path,
            sources: [ProgramSource(kind: .postgresql, connection: "test-source", envPrefix: "KOMO_SOURCE"),
                      ProgramSource(kind: .redis, config: "not-saved")],
            command: ["/usr/bin/true"], access: [.readOnly, .readWrite], idempotencyKey: "previous", sessionID: UUID())
        let item = try ServiceFavorite(service: service, request: request)
        let store = MonitorStore(storage: file)
        store.loadFavorites()
        try store.add(item)
        XCTAssertThrowsError(try store.add(item))
        XCTAssertEqual(store.favorite(for: service)?.id, item.id)
        let encrypted = try Data(contentsOf: file.directory.appending(path: "favorites.sealed"))
        for value in [root.path,"test-source","/usr/bin/true"] { XCTAssertNil(encrypted.range(of: Data(value.utf8))) }
        let reopened = MonitorStore(storage: file)
        reopened.loadFavorites()
        let saved = try XCTUnwrap(reopened.stoppedFavorites.first)
        XCTAssertEqual(saved.id, item.id)
        XCTAssertEqual(saved.request.sources.count, 1)
        XCTAssertEqual(saved.request.access, [.readOnly])
        XCTAssertNil(saved.request.idempotencyKey)
        XCTAssertNil(saved.request.sessionID)
        XCTAssertTrue(saved.matches(search: "53712"))
        XCTAssertTrue(saved.matches(search: "sample"))
        XCTAssertFalse(saved.matches(search: "wrong"))
        let view = NSHostingView(rootView: StoppedFavoriteRow(item: saved, remove: {}).environmentObject(reopened))
        view.frame = NSRect(x: 0, y: 0, width: 706, height: 80)
        view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(view.fittingSize.height, 0)
        reopened.remove(saved)
        XCTAssertTrue(try file.favorites().isEmpty)
    }

    func testRedisRequiresProjectConfigButNoDatabaseSource() throws {
        let root = try project()
        let exe = root.appending(path: "redis-server")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: exe.path)
        let conf = root.appending(path: "local.conf")
        try Data().write(to: conf)
        let service = MonitoredService(pid: 90, command: "redis-server", userID: geteuid(),
            worktree: root.resolvingSymlinksInPath().path, branch: "sample", ports: [16300], addresses: [])
        let item = try ServiceFavorite(service: service, request: ProgramRequest(directory: root.path,
            sources: [], command: [exe.path, conf.path]))
        XCTAssertFalse(item.managed)
        XCTAssertThrowsError(try ServiceFavorite(service: service, request: ProgramRequest(directory: root.path,
            sources: [], command: [exe.path, "127.0.0.1:16300"])))
        try FileManager.default.removeItem(at: conf)
        XCTAssertThrowsError(try item.validate())
    }

    func testManagedClickRechecksEveryTimeAndNeverFallsBack() throws {
        let root = try project()
        var service = sample(root)
        service = MonitoredService(pid: service.pid, command: service.command, userID: service.userID,
                                   worktree: service.worktree, branch: service.branch, ports: [], addresses: [])
        let item = try ServiceFavorite(service: service, request: ProgramRequest(directory: root.path,
            sources: [ProgramSource(kind: .postgresql, connection: "demo", envPrefix: "KOMO_SOURCE")],
            command: ["/usr/bin/true"], access: [.readOnly]))
        var calls: [ProgramRequest] = []
        for _ in 0..<2 {
            let pid = try item.launch { input in
                calls.append(input)
                return ["decision":"allowed","pid":123]
            }
            XCTAssertEqual(pid, 123)
        }
        XCTAssertEqual(calls.map { $0.command != nil }, [false,true,false,true])
        XCTAssertNil(calls[0].access)
        XCTAssertNotEqual(calls[1].idempotencyKey, calls[3].idempotencyKey)
        XCTAssertThrowsError(try item.launch { input in
            XCTAssertNil(input.command)
            return ["decision":"paused"]
        })
        try "ref: refs/heads/changed".write(to: root.appending(path: ".git/HEAD"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try item.launch { _ in XCTFail("branch changed"); return [:] })
    }

    func testManagedRecipeCaptureAndRelaunchThroughDesktop() throws {
        let root = try project()
        let vault = PermitFile(directory: root.appending(path: "test-vault"))
        var registry = PermitRegistry()
        let db = PermitConnection(alias: "test-source", target: ConnectionTarget(kind: .postgresql,
            address: "localhost:5432", resource: "sample", account: "test"), credentialID: UUID())
        registry.connections = [db]
        registry.grants = [PermitGrant(connectionID: db.id, targetRevision: db.targetRevision,
            operation: .program, purpose: "program", source: "fixture",
            expiresAt: .now.addingTimeInterval(600), grantedAt: .now.addingTimeInterval(-1))]
        registry = try vault.save(registry)
        let runs = ProgramRuns(directory: root.appending(path: "runs"))
        let client = PermitServiceClient(directory: root.appending(path: "sock").path)
        let server = try PermitService(directory: client.directory, program: { input in
            let database = DatabaseRead(file: vault, credentialExists: { _ in true }, readCredential: { _ in "test-only" })
            return try runs.run(input, launch: ProgramLaunch(database: database, confirm: { _ in true }))
        })
        defer { withExtendedLifetime(server) {} }
        let request = ProgramRequest(directory: root.path,
            sources: [ProgramSource(kind: .postgresql, connection: db.alias, envPrefix: "KOMO_SOURCE"),
                      ProgramSource(kind: .redis, config: "not-read")], command: ["/bin/sleep", "20"],
            idempotencyKey: "first", sessionID: UUID())
        let response = try client.program(request)
        let pid = Int32(try XCTUnwrap(response["pid"] as? Int))
        defer { if runs.recipe(for: pid) != nil { _ = kill(pid, SIGTERM) } }
        let recipe = try XCTUnwrap(runs.recipe(for: pid))
        XCTAssertNil(recipe.sessionID)
        XCTAssertNil(recipe.idempotencyKey)
        XCTAssertEqual(recipe.sources.count, 1)
        XCTAssertEqual(recipe.sources.first?.connection, db.alias)
        let service = MonitoredService(pid: pid, command: "sleep", userID: geteuid(),
            worktree: root.resolvingSymlinksInPath().path, branch: "sample", ports: [], addresses: [])
        let item = try ServiceFavorite(service: service, request: recipe)
        let id = try XCTUnwrap((response["executionId"] as? String).flatMap(UUID.init(uuidString:)))
        _ = try runs.query(.cancel(id))
        for _ in 0..<30 where runs.recipe(for: pid) != nil { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertNil(runs.recipe(for: pid))
        let next = try item.launch(client: client.program)
        defer { if runs.recipe(for: next) != nil { _ = kill(next, SIGTERM) } }
        XCTAssertNotEqual(next, pid)
        XCTAssertNotNil(runs.recipe(for: next))
        registry.grants[0].pausedAt = .now
        _ = try vault.save(registry)
        XCTAssertThrowsError(try item.launch(client: client.program))
    }

    func testTemporaryLocalServiceCaptureStopAndRelaunch() throws {
        let root = try project()
        let script = root.appending(path: "fixture.rb")
        let ruby = "/usr/bin/ruby"
        guard FileManager.default.isExecutableFile(atPath: ruby) else { throw XCTSkip("No local Ruby runtime") }
        try """
        require 'socket'
        listener = TCPServer.new('127.0.0.1', 0)
        sleep 30
        """.write(to: script, atomically: true, encoding: .utf8)
        let original = Process()
        original.executableURL = URL(fileURLWithPath: ruby)
        original.currentDirectoryURL = root
        original.arguments = ["fixture.rb"]
        try original.run()
        defer { if original.isRunning { original.terminate() } }
        func listener(_ pid: Int32) throws -> MonitoredService {
            for _ in 0..<10 {
                if let row = try ServiceScanner.scan(rootFilter: root.path).first(where: { $0.pid == pid }) { return row }
                Thread.sleep(forTimeInterval: 0.1)
            }
            throw FavoriteError.failed
        }
        let service = try listener(original.processIdentifier)
        let draft = try FavoriteDraft.capture(service)
        XCTAssertEqual(draft.arguments.last, "fixture.rb")
        let item = try ServiceFavorite(service: service, request: ProgramRequest(directory: draft.directory,
            sources: [], command: draft.arguments))
        XCTAssertThrowsError(try item.launch())
        original.terminate()
        original.waitUntilExit()
        let pid = try item.launch { _ in XCTFail("Local launch must not use a database grant"); return [:] }
        defer { _ = kill(pid, SIGTERM) }
        XCTAssertNotEqual(pid, original.processIdentifier)
        XCTAssertEqual(try listener(pid).worktree, service.worktree)
    }
}
