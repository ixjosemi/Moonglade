import Foundation

public enum InputError: Error, Equatable, Sendable {
    case payloadTooLarge
}

public enum BoundedInput {
    public static let maximumPayloadSize = 1_048_576
    /// Claude's PostToolUse carries the tool's input and response, so a large
    /// Write arrives with its content twice. Hook stdin comes from the local
    /// agent and only needs a bound that stops a runaway, not a tight one.
    public static let maximumHookPayloadSize = 16 * maximumPayloadSize

    public static func read(from handle: FileHandle, maximumSize: Int = maximumPayloadSize) throws -> Data {
        let data = try handle.read(upToCount: maximumSize + 1) ?? Data()
        guard data.count <= maximumSize else {
            throw InputError.payloadTooLarge
        }
        return data
    }
}
