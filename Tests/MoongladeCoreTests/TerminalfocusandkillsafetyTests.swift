import Foundation
import MoongladeCore

func testGitInspectorResolvesRelativePointersAtNearestRepository() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let parentGit = root.appendingPathComponent(".git")
    let child = root.appendingPathComponent("sub")
    let metadata = parentGit.appendingPathComponent("modules/sub")
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    try Data("ref: refs/heads/parent\n".utf8).write(to: parentGit.appendingPathComponent("HEAD"))
    try Data("ref: refs/heads/child\n".utf8).write(to: metadata.appendingPathComponent("HEAD"))
    try Data("gitdir: ../.git/modules/sub\n".utf8).write(to: child.appendingPathComponent(".git"))
    try expect(GitWorkspaceInspector.branchName(forWorkingDirectory: child.path), equals: "child",
               "relative gitdir belongs to the .git file directory")
}

func testGitInspectorStopsAtInvalidNearestGitEntry() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let parentGit = root.appendingPathComponent(".git")
    let child = root.appendingPathComponent("sub")
    try FileManager.default.createDirectory(at: parentGit, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    try Data("ref: refs/heads/parent\n".utf8).write(to: parentGit.appendingPathComponent("HEAD"))
    let childGit = child.appendingPathComponent(".git")
    try Data("invalid pointer\n".utf8).write(to: childGit)
    try expect(GitWorkspaceInspector.branchName(forWorkingDirectory: child.path), equals: nil,
               "unreadable repository metadata cannot borrow the parent branch")
    try FileManager.default.removeItem(at: childGit)
    try FileManager.default.createSymbolicLink(at: childGit, withDestinationURL: parentGit)
    try expect(GitWorkspaceInspector.branchName(forWorkingDirectory: child.path), equals: nil,
               "a symlinked .git is a repository boundary even when rejected")
}

func testGitInspectorValidatesDetachedHeadsAndRejectsReftableSentinel() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let git = root.appendingPathComponent(".git")
    try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
    let head = git.appendingPathComponent("HEAD")
    for invalid in ["ref: refs/heads/.invalid", "ref: refs/tags/v1", "garbage", String(repeating: "a", count: 39), String(repeating: "z", count: 40)] {
        try Data("\(invalid)\n".utf8).write(to: head)
        try expect(GitWorkspaceInspector.branchName(forWorkingDirectory: root.path), equals: nil,
                   "only branch refs and full commit hashes are displayable: \(invalid)")
    }
    for count in [40, 64] {
        try Data((String(repeating: "a", count: count) + "\n").utf8).write(to: head)
        try expect(GitWorkspaceInspector.branchName(forWorkingDirectory: root.path), equals: "aaaaaaa",
                   "SHA-1 and SHA-256 detached HEADs show a short hash")
    }
}

func testGitInspectorReadsGroupWritableDisplayMetadata() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let metadata = root.appendingPathComponent("metadata")
    let worktree = root.appendingPathComponent("worktree")
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
    let head = metadata.appendingPathComponent("HEAD")
    let pointer = worktree.appendingPathComponent(".git")
    try Data("ref: refs/heads/shared\n".utf8).write(to: head)
    try Data("gitdir: ../metadata\n".utf8).write(to: pointer)
    try FileManager.default.setAttributes([.posixPermissions: 0o664], ofItemAtPath: head.path)
    try FileManager.default.setAttributes([.posixPermissions: 0o664], ofItemAtPath: pointer.path)
    try expect(GitWorkspaceInspector.branchName(forWorkingDirectory: worktree.path), equals: "shared",
               "display-only git reads allow shared repository modes")
}

func testTerminalSafetyEscapesCombiningSequences() throws {
    try expect(FocusPlanner.appleScriptString("\\\u{0301}\"\u{0301}\n\u{0301}\r\u{0301}"),
               equals: "\\\\\u{0301}\\\"\u{0301} \u{0301} \u{0301}", "special bytes remain escaped before combining marks")
    for kind in ["orca", "herdr"] {
        let terminal = kind == "orca"
            ? TerminalContext(termProgram: "Orca", orcaTerminalHandle: "-\u{0301}handle")
            : TerminalContext(herdrPaneID: "-\u{0301}pane", herdrSocketPath: "/tmp/herdr.sock")
        let session = AgentSession(tool: .claude, sessionID: "combining", pid: 1, status: .working, cwd: "/tmp", startedAt: Date(), updatedAt: Date(), terminal: terminal)
        do {
            _ = try FocusPlanner.actions(for: session)
            throw TestFailure.expectation("option-like \(kind) identifier accepted")
        } catch is FocusError {}
    }
}

func testTerminalSafetyExecutableFixtures() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let target = directory.appendingPathComponent("mise")
    let shim = directory.appendingPathComponent("herdr")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: shim, withDestinationURL: target)
    for mode in [0o777, 0o644, 0o775] {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: target.path)
        do {
            _ = try FocusActionRunner.executableURL(named: "herdr", in: [directory.path])
            throw TestFailure.expectation("unsafe executable mode \(mode) accepted")
        } catch is CocoaError {}
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
    try expect(FocusActionRunner.executableURL(named: "herdr", in: [directory.path]).path,
               equals: shim.path, "validate resolved target but execute shim name")
    try FileManager.default.removeItem(at: shim)
    try FileManager.default.createDirectory(at: shim, withIntermediateDirectories: true)
    do {
        _ = try FocusActionRunner.executableURL(named: "herdr", in: [directory.path])
        throw TestFailure.expectation("directory accepted as executable")
    } catch is CocoaError {}
}
