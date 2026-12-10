import Foundation
import Metal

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

/// Loads a compiled Metal library the way the GPU will, before SwiftUI is
/// handed it.
///
/// A file being present proves nothing: Metal rejects a library built for a
/// newer Metal language than the running OS supports, and SwiftUI draws a
/// layer effect from such a library as a fully transparent layer rather
/// than failing. Only a library Metal has actually loaded on this system,
/// with the function in it, may reach a shader.
public enum ShaderLibraryProbe {
    public static func validate(libraryAt url: URL, containing functionName: String) throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw ShaderLibraryError.noMetalDevice
        }
        let library = try device.makeLibrary(URL: url)
        guard library.functionNames.contains(functionName) else {
            throw ShaderLibraryError.missingFunction(functionName)
        }
    }
}
