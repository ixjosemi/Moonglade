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
