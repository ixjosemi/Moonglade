import Darwin
import Foundation

import MoongladeCore

/// The name the repository itself gives a session's document. Documents
/// stored under any other name are not loaded, so tests that write state
/// files by hand go through here.
func stateDocumentURL(in directory: URL, sessionID: String, tool: AgentTool = .claude) throws -> URL {
    let encoded = try StateRepository(directoryURL: directory).encodedIdentifierForTesting(sessionID)
    return directory.appendingPathComponent("\(tool.rawValue)-\(encoded).json")
}

func temporaryStateRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

func persistenceSession(
    _ sessionID: String,
    status: SessionStatus,
    pid: Int32 = 4_000,
    updatedAt seconds: TimeInterval = 1
) -> AgentSession {
    AgentSession(
        tool: .claude,
        sessionID: sessionID,
        pid: pid,
        status: status,
        cwd: "/tmp/\(sessionID)",
        startedAt: Date(timeIntervalSince1970: 0),
        updatedAt: Date(timeIntervalSince1970: seconds)
    )
}

func testADocumentWhoseNameIsNotItsSessionsIsNotLoaded() throws {
    let directory = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = StateRepository(directoryURL: directory)
    try repository.save(persistenceSession("named", status: .working))
    // Newer than the canonical document, but stored under a name no writer
    // gives this session, so nothing could ever remove it.
    try validStateJSON(sessionID: "named", status: "needs_attention")
        .write(to: directory.appendingPathComponent("claude-Z.json"))
    let oversizedID = String(repeating: "x", count: 200)
    try validStateJSON(sessionID: oversizedID, status: "needs_attention")
        .write(to: directory.appendingPathComponent("claude-x.json"))

    let snapshot = try repository.loadSnapshot()

    try expect(snapshot.sessions.map(\.status), equals: [.working], "only the canonical document loads")
    try repository.pruneOrphanedEnrichments(against: snapshot)
}
