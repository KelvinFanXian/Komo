import SwiftUI
import XCTest
@testable import Komo

final class ServiceDiscoveryTests: XCTestCase {
    private func projectBranch(at root: String) throws -> String {
        try XCTUnwrap(GitWorktree.find(from: root)).branch
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.resolvingSymlinksInPath()
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func testRedisListenerRemainsVisibleWithoutGitCommand() throws {
        let project = try temporaryRoot().appending(path: "sample-project")
        let cwd = project.appending(path: ".local/cache")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        try write("ref: refs/heads/main\n", to: project.appending(path: ".git/HEAD"))

        let services = try ServiceScanner.scan(rootFilter: project.path) { executable, args in
            switch executable {
            case "/bin/ps": return ""
            case "/usr/sbin/lsof" where args.contains("cwd"):
                return "p42\nfcwd\nn\(cwd.path)\n"
            case "/usr/sbin/lsof":
                return "p42\ncredis-server\nu\(geteuid())\nf8\nn127.0.0.1:16379\n"
            default:
                XCTFail("服务发现调用了额外的命令 \(executable)")
                return nil
            }
        }
        XCTAssertEqual(services.count, 1)
        let service = try XCTUnwrap(services.first)
        XCTAssertEqual(service.pid, 42)
        XCTAssertEqual(service.runtime, .redis)
        XCTAssertEqual(service.worktree, project.path)
        XCTAssertEqual(service.group, .branch("main"))
        XCTAssertEqual(service.ports, [16379])
    }

    func testNestedServiceUsesNearestCheckoutAndTracksBranchChanges() throws {
        let base = try temporaryRoot()
        let project = base.appending(path: "项目 a")
        let cwd = project.appending(path: ".local/cache")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        XCTAssertNil(GitWorktree.find(from: cwd.path))
        try write("ref: refs/heads/parent", to: base.appending(path: ".git/HEAD"))
        let head = project.appending(path: ".git/HEAD")
        try write("ref: refs/heads/feature/来料\n", to: head)
        XCTAssertEqual(GitWorktree.find(from: cwd.path), GitWorktree(root: project.path, branch: "feature/来料"))
        try write("ref: refs/heads/main\n", to: head)
        XCTAssertEqual(GitWorktree.find(from: cwd.path)?.branch, "main")
    }

    func testLinkedWorktreeUsesPrivateHeadForAbsoluteAndRelativePaths() throws {
        let base = try temporaryRoot()
        let metadata = base.appending(path: "repo/.git/worktrees/linked repo")
        let project = base.appending(path: "linked repo")
        try write("ref: refs/heads/main", to: base.appending(path: "repo/.git/HEAD"))
        let head = metadata.appending(path: "HEAD")
        for path in [metadata.path, "../repo/.git/worktrees/linked repo"] {
            try write("gitdir: \(path)\r\n", to: project.appending(path: ".git"))
            try write("ref: refs/heads/feature/a\n", to: head)
            XCTAssertEqual(GitWorktree.find(from: project.path), GitWorktree(root: project.path, branch: "feature/a"))
            try write(String(repeating: "a", count: 40), to: head)
            XCTAssertEqual(GitWorktree.find(from: project.path), GitWorktree(root: project.path, branch: ""))
        }
    }

    func testBrokenNestedCheckoutDoesNotFallThroughToParent() throws {
        let base = try temporaryRoot()
        try write("ref: refs/heads/outer", to: base.appending(path: ".git/HEAD"))
        let nested = base.appending(path: "nested")
        for line in ["invalid", "gitdir: ../missing", "gitdir: ../.git\nextra", String(repeating: "x", count: 9000)] {
            try write(line, to: nested.appending(path: ".git"))
            XCTAssertNil(GitWorktree.find(from: nested.path))
        }
    }

    func testParsesSeveralPortsWithoutMixingProcesses() {
        let output = """
        p42
        cjava
        u501
        f8
        n127.0.0.1:48090
        f9
        n[::1]:48091
        p43
        cnode
        u501
        f10
        n127.0.0.1:5180
        """
        let processes = LsofParser.parse(output)
        XCTAssertEqual(processes.count, 2)
        XCTAssertEqual(processes[0].ports, [48090, 48091])
        XCTAssertEqual(processes[0].pid, 42)
        XCTAssertEqual(processes[1].ports, [5180])
        XCTAssertEqual(processes[1].command, "node")
    }

    func testRejectsChangedProcessBeforeStop() {
        let original = MonitoredService(pid: 42, command: "node", userID: 501,
                                        worktree: "/project/feature", branch: "feature/a",
                                        ports: [5180], addresses: ["127.0.0.1:5180"])
        let reusedPID = MonitoredService(pid: 42, command: "node", userID: 501,
                                         worktree: "/project/other", branch: "feature/b",
                                         ports: [5180], addresses: ["127.0.0.1:5180"])
        let movedPort = MonitoredService(pid: 42, command: "node", userID: 501,
                                         worktree: "/project/feature", branch: "feature/a",
                                         ports: [5182], addresses: ["127.0.0.1:5182"])
        XCTAssertFalse(original.matchesForStop(reusedPID))
        XCTAssertFalse(original.matchesForStop(movedPort))
        XCTAssertTrue(original.matchesForStop(original))
    }

    func testDiscoversOnlyOwnJavaProcessesAndParsesJarIdentity() {
        let processList = """
        43065   501 /Library/Java/bin/java
        66757   501 /Library/Java/bin/java
        70000   502 /Library/Java/bin/java
        80000   501 /usr/local/bin/node
        """
        XCTAssertEqual(JavaProcessParser.processIDs(processList, userID: 501), [43065, 66757])
        let details = "Mon Nov 30 08:44:11 2026     /Library/Java/bin/java -jar /tmp/server.jar --server.port=48092\n"
        let identity = JavaProcessParser.identity(details)
        XCTAssertEqual(identity?.startedAt, "Mon Nov 30 08:44:11 2026")
        XCTAssertEqual(identity?.jarPath, "/tmp/server.jar")
        XCTAssertNil(JavaProcessParser.identity("Mon Nov 30 08:44:11 2026     java -version"))
    }

    func testJavaLaunchedFromParentUsesJarWorktree() throws {
        let base = try temporaryRoot()
        let project = base.appending(path: "api project")
        let jar = project.appending(path: "target/server.jar")
        try write("", to: jar)
        try write("ref: refs/heads/api", to: project.appending(path: ".git/HEAD"))
        for path in [jar.path, "api project/target/server.jar"] {
            XCTAssertEqual(ServiceScanner.worktree(cwd: base.path, jarPath: path),
                           GitWorktree(root: project.path, branch: "api"))
        }
        XCTAssertNil(ServiceScanner.worktree(cwd: base.path, jarPath: "api project/target/missing.jar"))
        XCTAssertNil(ServiceScanner.worktree(cwd: base.path, jarPath: nil))
        try write("ref: refs/heads/base", to: base.appending(path: ".git/HEAD"))
        XCTAssertEqual(ServiceScanner.worktree(cwd: base.path, jarPath: jar.path)?.root, base.path)
    }

    func testNonListeningJavaStopRequiresSameLaunchIdentityAndState() {
        let identity = JavaProcessIdentity(startedAt: "Mon Nov 30 08:44:11 2026",
                                           launchCommand: "java -jar /tmp/server.jar",
                                           jarPath: "/tmp/server.jar")
        let original = MonitoredService(pid: 42, command: "java", userID: 501,
                                        worktree: "/project/api", branch: "main",
                                        ports: [], addresses: [], javaIdentity: identity)
        var reused = original
        reused.javaIdentity = JavaProcessIdentity(startedAt: "Wed Dec 9 14:01:37 2026",
                                                 launchCommand: identity.launchCommand,
                                                 jarPath: identity.jarPath)
        let nowListening = MonitoredService(pid: 42, command: "java", userID: 501,
                                            worktree: "/project/api", branch: "main",
                                            ports: [48092], addresses: ["127.0.0.1:48092"],
                                            javaIdentity: identity)
        XCTAssertTrue(original.matchesForStop(original))
        XCTAssertFalse(original.matchesForStop(reused))
        XCTAssertFalse(original.matchesForStop(nowListening))
    }

    func testDetachedWorktreesRemainSeparateDirectoryGroups() {
        let admin = MonitoredService(pid: 42, command: "node", userID: 501,
                                     worktree: "/project/smt-fix-admin-ui", branch: "",
                                     ports: [5180], addresses: ["127.0.0.1:5180"])
        let api = MonitoredService(pid: 43, command: "java", userID: 501,
                                   worktree: "/project/smt-fix-api", branch: "",
                                   ports: [48091], addresses: ["127.0.0.1:48091"])
        let checkedOut = MonitoredService(pid: 44, command: "node", userID: 501,
                                          worktree: "/project/other", branch: "test",
                                          ports: [5182], addresses: ["127.0.0.1:5182"])

        XCTAssertEqual(admin.group, .directory(admin.worktree))
        XCTAssertEqual(admin.group.title, "smt-fix-admin-ui")
        XCTAssertEqual(api.group, .directory(api.worktree))
        XCTAssertNotEqual(admin.group, api.group)
        XCTAssertEqual(checkedOut.group, .branch("test"))
    }

    func testDefaultScopeExcludesPackageManagersOutsideHome() {
        let home = "/Users/developer"
        XCTAssertFalse(ServiceScope.includes(worktree: "/opt/homebrew", selectedRoot: nil, home: home))
        XCTAssertFalse(ServiceScope.includes(worktree: "/Users/developer/Library/Tools", selectedRoot: nil, home: home))
        XCTAssertTrue(ServiceScope.includes(worktree: "/Users/developer/github/Keen", selectedRoot: nil, home: home))
        XCTAssertTrue(ServiceScope.includes(worktree: "/opt/projects/app", selectedRoot: "/opt/projects", home: home))
    }

    private func fixtureValue(_ key: String) throws -> String {
        guard let value = ProcessInfo.processInfo.environment[key] else {
            throw XCTSkip("实机用例未指定 \(key)")
        }
        return value
    }

    @MainActor
    func testLiveServiceAtExpectedPortWhenRequested() async throws {
        let value = try fixtureValue("KOMO_EXPECT_PORT")
        let port = try XCTUnwrap(Int(value))
        let expectedBranch = ProcessInfo.processInfo.environment["KOMO_EXPECT_BRANCH"]
        let services = try ServiceScanner.scan(rootFilter: nil)
        let service = try XCTUnwrap(services.first { $0.ports.contains(port) })
        if let expectedBranch { XCTAssertEqual(service.branch, expectedBranch) }
        // Exercise the same grouping and visibility path without switching the user's active tab.
        let store = MonitorStore()
        await store.refresh()
        XCTAssertTrue(store.groups.contains(service.group))
        let row = try XCTUnwrap(store.services(in: service.group, matching: "").first { $0.pid == service.pid })
        XCTAssertEqual(row.worktree, service.worktree)
        XCTAssertEqual(row.runtime, service.runtime)
        let view = NSHostingView(rootView: DashboardView().environmentObject(store))
        view.frame = NSRect(x: 0, y: 0, width: 1080, height: 800)
        view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(view.fittingSize.height, 0)
        print("LIVE SERVICE \(port): \(service.worktree) # \(service.branch)")
    }

    func testFindsExpectedNonListeningJavaWhenRequested() throws {
        let value = try fixtureValue("KOMO_EXPECT_UNLISTENING_PID")
        let pid = try XCTUnwrap(Int32(value))
        let services = try ServiceScanner.scan(rootFilter: nil)
        let service = try XCTUnwrap(services.first { $0.pid == pid })
        XCTAssertEqual(service.runtime, .java)
        XCTAssertFalse(service.isListening)
        XCTAssertNotNil(service.javaIdentity)
    }

    func testStopsTemporaryNonListeningJavaWhenRequested() throws {
        let value = try fixtureValue("KOMO_STOP_UNLISTENING_PID")
        let pid = try XCTUnwrap(Int32(value))
        let projectRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
        let service = try XCTUnwrap(ServiceScanner.scan(rootFilter: projectRoot).first { $0.pid == pid })
        XCTAssertFalse(service.isListening)
        try ServiceController.stop(service)
        XCTAssertFalse(try ServiceScanner.scan(rootFilter: projectRoot).contains { $0.pid == pid })
    }

    func testInfrastructurePortIsExcludedWhenRequested() throws {
        let value = try fixtureValue("KOMO_EXCLUDE_PORT")
        let port = try XCTUnwrap(Int(value))
        XCTAssertFalse(try ServiceScanner.scan(rootFilter: nil).contains { $0.ports.contains(port) })
    }

    func testStopsOnlyRequestedTemporaryServiceWhenRequested() throws {
        let value = try fixtureValue("KOMO_STOP_PORT")
        let port = try XCTUnwrap(Int(value))
        let projectRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
        let service = try XCTUnwrap(ServiceScanner.scan(rootFilter: projectRoot).first { $0.ports.contains(port) })
        XCTAssertEqual(service.branch, try projectBranch(at: projectRoot))
        try ServiceController.stop(service)
        let remaining = try ServiceScanner.scan(rootFilter: projectRoot)
        XCTAssertFalse(remaining.contains { $0.pid == service.pid && $0.ports.contains(port) })
    }

    @MainActor
    func testStopsOnlyVisibleBranchServicesWhenRequested() async throws {
        let value = try fixtureValue("KOMO_STOP_PORTS")
        let ports = Set(value.split(separator: ",").compactMap { Int($0) })
        XCTAssertEqual(ports.count, 2)
        let projectRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
        let targets = try ServiceScanner.scan(rootFilter: projectRoot).filter { !ports.isDisjoint(with: $0.ports) }
        XCTAssertEqual(targets.count, 2)
        let branch = try projectBranch(at: projectRoot)
        XCTAssertTrue(targets.allSatisfy { $0.branch == branch })
        let store = MonitorStore()
        await store.stop(targets)
        XCTAssertFalse(store.isStopping)
        XCTAssertNil(store.message)
        let remaining = try ServiceScanner.scan(rootFilter: projectRoot)
        XCTAssertFalse(remaining.contains { !ports.isDisjoint(with: $0.ports) })
    }
}
