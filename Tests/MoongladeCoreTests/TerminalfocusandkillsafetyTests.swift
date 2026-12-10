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
