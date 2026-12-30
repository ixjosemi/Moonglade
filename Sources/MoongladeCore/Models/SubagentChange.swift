import Foundation

/// What one event says about the subagents its session has running.
package enum SubagentChange: Equatable, Sendable {
    case none
    /// This one runs.
    case running(String)
    /// This one ended.
    case ended(String)
    /// None but these can still run.
    case onlyAmong(Set<String>)

    /// Far above the 64 subagents Claude Code runs at once by default.
    package static let maximumRunning = 256
    private static let maximumIdentifierBytes = 128

    func applied(to subagents: [String]?) -> [String]? {
        let subagents = subagents ?? []
        switch self {
        case .none:
            return subagents
        case let .running(identifier):
            guard !identifier.isEmpty,
                  identifier.utf8.count <= Self.maximumIdentifierBytes,
                  !subagents.contains(identifier) else { return subagents }
            return Array((subagents + [identifier]).suffix(Self.maximumRunning))
        case let .ended(identifier):
            return subagents.filter { $0 != identifier }
        case let .onlyAmong(identifiers):
            return subagents.filter(identifiers.contains)
        }
    }
}
