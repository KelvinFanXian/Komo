#!/usr/bin/swift
import AppKit
import Darwin
import Foundation
import Security

let fm = FileManager.default
let identifier = "com.kelvin.kmonitor"
let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().appending(path: ".build/app/Komo.app")
let arguments = CommandLine.arguments.dropFirst()
let directory = arguments.filter { $0 != "--restart" }
let destination = URL(fileURLWithPath: directory.first ?? "/Applications", isDirectory: true)
    .resolvingSymlinksInPath().appending(path: "Komo.app")

func failure(_ message: String) -> NSError {
    NSError(domain: "Komo.install", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

func verify(_ app: URL) throws -> Int {
    let plist = try Data(contentsOf: app.appending(path: "Contents/Info.plist"))
    guard let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
          info["CFBundleIdentifier"] as? String == identifier,
          info["CFBundleExecutable"] as? String == "Komo",
          let version = info["CFBundleVersion"] as? String, let number = Int(version),
          app.resolvingSymlinksInPath().path == app.path else { throw failure("应用包或安装路径无效") }
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
          SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess
    else { throw failure("应用签名验证失败") }
    return number
}

func install() throws {
    guard directory.count <= 1, directory.first?.hasPrefix("-") != true,
          destination.path != source.standardizedFileURL.path else {
        throw failure("用法：swift Scripts/install-app.swift [--restart] [安装目录]")
    }
    let parent = destination.deletingLastPathComponent()
    let temp = parent.appending(path: ".komo-install-" + UUID().uuidString)
    try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: temp) }
    let staged = temp.appending(path: "Komo.app")
    try fm.copyItem(at: source, to: staged)
    let version = try verify(staged)
    let previous = fm.fileExists(atPath: destination.path) ? try verify(destination) : nil
    if let previous, previous > version { throw failure("不能覆盖更高版本的 Komo") }

    // Never terminate a host's stdio workers, or launch a desktop service that was off.
    let desktop = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first {
        $0.bundleURL?.resolvingSymlinksInPath().path == destination.path && $0.activationPolicy != .prohibited
    }
    if let desktop {
        guard arguments.contains("--restart") else { throw failure("请先退出 Komo，或用 --restart 仅重启 Komo") }
        guard desktop.terminate() else { throw failure("Komo 未接受退出请求，未安装") }
        let limit = Date().addingTimeInterval(10)
        while !desktop.isTerminated && Date() < limit {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        guard desktop.isTerminated else { throw failure("Komo 尚未退出，未安装") }
    }

    if previous != nil {
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
            throw failure("替换失败，原应用已保留")
        }
    } else {
        try fm.moveItem(at: staged, to: destination)
    }
    print("已安装 " + destination.path)
    if let previous, previous < 5 {
        print("首次从 0.2.2 或更早版本升级，需重新加载一次 Komo MCP。")
    }
    if desktop != nil {
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-g", destination.path]
        try open.run()
        open.waitUntilExit()
        guard open.terminationStatus == 0 else { throw failure("已升级，请手动打开 Komo") }
    }
}

do { try install() } catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
