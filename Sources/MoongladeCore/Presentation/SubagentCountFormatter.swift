import Foundation

/// The count of running subagents as a session row words it, on screen and
/// for VoiceOver.
public enum SubagentCountFormatter {
    public static func string(for count: Int) -> String {
        count == 1 ? "1 subagent" : "\(count) subagents"
    }
}
