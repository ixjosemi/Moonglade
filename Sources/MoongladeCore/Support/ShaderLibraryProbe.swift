import Foundation

public enum ShaderLibraryError: Error, Equatable, Sendable, CustomStringConvertible {
    case noMetalDevice
    case missingFunction(String)

    public var description: String {
        switch self {
        case .noMetalDevice:
            "no Metal device is available"
        case let .missingFunction(name):
            "the library has no function named \(name)"
        }
    }
}

/// Decides whether a compiled Metal library may reach a shader.
///
/// A file being present proves nothing: Metal rejects a library built for a
/// newer Metal language than the running OS supports, and SwiftUI draws a
/// layer effect from such a library as a fully transparent layer rather
/// than failing. Only a library Metal has actually loaded on this system,
/// with the function in it, may reach a shader.
///
/// The load itself is the caller's: `loadFunctionNames` loads the library
/// through Metal and returns its function names, throwing when Metal refuses
/// it. Metal stays out of MoongladeCore because the hook CLI links it and
/// runs on every agent event.
public enum ShaderLibraryProbe {
    public static func validate(
        containing functionName: String,
        loadFunctionNames: () throws -> [String]
    ) throws {
        guard try loadFunctionNames().contains(functionName) else {
            throw ShaderLibraryError.missingFunction(functionName)
        }
    }
}
