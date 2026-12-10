import Darwin
import Foundation
import MoongladeCore

private func codexMetadata(
    id: String = "019afb11-55a1-7000-8000-000000000001",
    timestamp: String = "2026-12-09T23:59:59.123Z",
    cwd: String = "/tmp/codex-rollout-project",
    extra: String = #", "source":"cli""#
) -> String {
    #"{"timestamp":"\#(timestamp)","type":"session_meta","payload":{"id":"\#(id)","timestamp":"\#(timestamp)","cwd":"\#(cwd)","originator":"codex_cli_rs","cli_version":"0.164.0"\#(extra)}}"#
}

private func codexEvent(_ type: String, timestamp: String = "2026-12-10T00:00:01.456Z") -> String {
    #"{"timestamp":"\#(timestamp)","type":"event_msg","payload":{"type":"\#(type)","turn_id":"019afb11-55a1-7000-8000-000000000002"}}"#
}

func testCodexRolloutAcceptsFractionalAndWholeSeconds() throws {
    for timestamp in ["2026-12-09T23:59:59.123Z", "2026-12-09T23:59:59Z"] {
        var parser = CodexRolloutParser(processID: 321)
        let session = try parser.consume(line: Data(codexMetadata(timestamp: timestamp).utf8))
            .unwrap(or: "valid rollout timestamp rejected: \(timestamp)")
        // Verify precision as well as acceptance; persistence rounds to seconds separately.
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let reference = formatter.date(from: "2026-12-09T23:59:59.123Z")!
        let fraction: TimeInterval = timestamp.contains(".123") ? 0 : -0.123
        try expect(abs(session.updatedAt.timeIntervalSince(reference) - fraction) < 0.00001,
                   equals: true, "rollout timestamp precision")
        try expect(session.startedAt, equals: session.updatedAt, "metadata start timestamp")
    }
}

func testCodexRolloutBindsOnlyFirstMetadata() throws {
    var parser = CodexRolloutParser(processID: 321)
    _ = parser.consume(line: Data(codexMetadata(timestamp: "2026-12-09T23:59:59Z").utf8))
    let copied = parser.consume(line: Data(codexMetadata(
        id: "copied-parent", timestamp: "2026-12-10T00:00:00Z"
    ).utf8))
    let event = parser.consume(line: Data(codexEvent("task_complete", timestamp: "2026-12-10T00:00:01Z").utf8))
    try expect(copied == nil, equals: true, "later metadata must not publish")
    try expect(event?.sessionID, equals: "019afb11-55a1-7000-8000-000000000001", "first identity wins")
}

func testCodexRolloutIgnoresSubagentsAndForkedHistory() throws {
    let sources = [
        #", "source":{"subagent":{"thread_spawn":{"parent_thread_id":"parent","depth":1}}}"#,
        #", "source":{"subagent":"review"}"#,
        #", "parent_thread_id":"parent""#,
    ]
    for source in sources {
        for includesParentMetadata in [false, true] {
            var parser = CodexRolloutParser(processID: 321)
            var lines = [codexMetadata(extra: source)]
            if includesParentMetadata {
                lines.append(codexMetadata(id: "parent"))
            }
            lines.append(codexEvent("task_complete"))
            try expect(lines.compactMap { parser.consume(line: Data($0.utf8)) }.isEmpty,
                       equals: true, "subagent rollout stays ignored, including copied history")
        }
    }
}

func testCodexRolloutUnknownSourceShapeStillBindsFirstMetadata() throws {
    // An unrecognised `source` must not drop the first record, or the
    // copied parent record behind it would become the file's identity.
    var parser = CodexRolloutParser(processID: 321)
    let first = parser.consume(line: Data(codexMetadata(
        timestamp: "2026-12-09T23:59:59Z", extra: #", "source":["future-shape"]"#
    ).utf8))
    _ = parser.consume(line: Data(codexMetadata(id: "copied-parent", timestamp: "2026-12-10T00:00:00Z").utf8))
    let event = parser.consume(line: Data(codexEvent("task_complete", timestamp: "2026-12-10T00:00:01Z").utf8))
    try expect(first?.sessionID, equals: "019afb11-55a1-7000-8000-000000000001", "unknown source binds")
    try expect(event?.sessionID, equals: "019afb11-55a1-7000-8000-000000000001", "copied parent ignored")
}

func testCodexRolloutAbortedTurnBecomesIdleWithoutCompletion() throws {
    var parser = CodexRolloutParser(processID: 321)
    _ = parser.consume(line: Data(codexMetadata(timestamp: "2026-12-09T23:59:59Z").utf8))
    _ = parser.consume(line: Data(codexEvent("task_started", timestamp: "2026-12-10T00:00:00Z").utf8))
    let aborted = try parser.consume(line: Data(codexEvent("turn_aborted", timestamp: "2026-12-10T00:00:01Z").utf8))
        .unwrap(or: "aborted turn was ignored")
    try expect(aborted.status, equals: .idle, "aborted turn status")
    try expect(aborted.attentionReason, equals: nil, "interrupt must not signal completion")
}

func testCodexRolloutPrefilterAllowsJSONWhitespace() throws {
    var parser = CodexRolloutParser(processID: 321)
    let metadata = codexMetadata(timestamp: "2026-12-09T23:59:59Z")
        .replacingOccurrences(of: #""type":"session_meta""#, with: "\"type\" \t: \"session_meta\"")
    try expect(parser.consume(line: Data(metadata.utf8)) != nil, equals: true, "spaced record discriminator")
    let response = #"{"timestamp":"2026-12-10T00:00:00Z","type":"response_item","payload":{"type":"message","content":[{"text":"session_meta and event_msg are prompt text"}]}}"#
    try expect(parser.consume(line: Data(response.utf8)) == nil, equals: true, "response content is ignored")
    try expect(parser.consume(line: Data(codexEvent("task_complete", timestamp: "2026-12-10T00:00:01Z").utf8))?.status,
               equals: .idle, "ignored records do not change parser identity")
}
