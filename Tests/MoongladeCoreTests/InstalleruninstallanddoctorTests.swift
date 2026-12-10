import Foundation
import Darwin

import MoongladeCore

// Installer, uninstall and doctor: the configuration Moonglade writes into
// agent settings must survive a round trip byte for byte, refuse anything it
// cannot rewrite faithfully, and never write through a path that leaves home.

/// A temporary home inside its own root, so symlink targets can sit outside it.
private func makeInstallerTestHome() throws -> (root: URL, home: URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let home = root.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return (root, home)
}

private func makeTestInstaller(home: URL) -> Installer {
    Installer(homeDirectoryURL: home, executableURL: Bundle.main.executableURL!)
}

private func writeFile(_ contents: String, to url: URL) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data(contents.utf8).write(to: url)
}

private func hookCommands(in settings: Data, event: String) throws -> [String] {
    let root = try JSONSerialization.jsonObject(with: settings) as? [String: Any]
    let hooks = root?["hooks"] as? [String: Any]
    let groups = hooks?[event] as? [[String: Any]] ?? []
    return groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
        .compactMap { $0["command"] as? String }
}

private func doctorCheck(_ title: String, home: URL) throws -> DoctorCheck {
    try InstallationDoctor(homeDirectoryURL: home).diagnose()
        .first { $0.title == title }
        .unwrap(or: "missing doctor check '\(title)'")
}

func testCLIPrintsUsageForHelpAndRejectsUnknownArguments() throws {
    for help in [["--help"], ["-h"], ["help"]] {
        try expect(try CLICommand.parse(arguments: help), equals: .help, "\(help) asks for help")
    }
    try expect(try CLICommand.parse(arguments: ["uninstall"]), equals: .uninstall, "uninstall")
    try expect(try CLICommand.parse(arguments: ["install"]), equals: .install, "install")
    for invalid in [[], ["instal"], ["install", "--force"]] {
        do {
            _ = try CLICommand.parse(arguments: invalid)
            throw TestFailure.expectation("\(invalid) was accepted")
        } catch let error as CLIError {
            try expect("\(error)".contains("usage: moonglade"), equals: true, "error carries usage: \(error)")
        }
    }
    for command in ["install", "uninstall", "doctor", "debug"] {
        try expect(CLICommand.usage.contains(command), equals: true, "usage lists \(command)")
    }
}

func testExecutablePathIsResolvedThroughSymlinks() throws {
    let (root, home) = try makeInstallerTestHome()
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = home.appendingPathComponent("real/moonglade")
    try writeFile("binary", to: binary)
    let link = home.appendingPathComponent("bin/moonglade")
    try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: binary)

    let resolved = try BundledResources.resolvedExecutableURL(atPath: link.path).unwrap(or: "unresolved")

    try expect(resolved.lastPathComponent, equals: "moonglade", "resolved name")
    try expect(resolved.deletingLastPathComponent().lastPathComponent, equals: "real", "a PATH symlink resolves to the binary")
    try expect(
        BundledResources.resolvedExecutableURL(atPath: home.appendingPathComponent("missing").path),
        equals: nil,
        "a missing executable does not resolve"
    )
}

