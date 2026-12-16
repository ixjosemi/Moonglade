import Foundation

/// A release version: dot-separated decimal components, compared
/// numerically so 0.10.0 follows 0.9.9. Tags carry a leading `v`
/// (`v0.7.0`); the bundle's `CFBundleShortVersionString` does not.
public struct ReleaseVersion: Comparable, Sendable, CustomStringConvertible {
    public let components: [Int]

    /// A bare version such as `0.7.0`. Anything else — a pre-release
    /// suffix, an empty component, `development` — is not a release.
    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var components: [Int] = []
        for part in parts {
            guard (1...6).contains(part.count),
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(part) else { return nil }
            components.append(value)
        }
        self.components = components
    }

    /// A release tag such as `v0.7.0`, the form `release.yml` publishes.
    public init?(tag: String) {
        guard tag.hasPrefix("v") else { return nil }
        self.init(String(tag.dropFirst()))
    }

    public var description: String {
        components.map(String.init).joined(separator: ".")
    }

    public static func < (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    public static func == (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        !(lhs < rhs) && !(rhs < lhs)
    }
}

/// A published release newer than the running app.
public struct AvailableUpdate: Equatable, Sendable {
    public let version: ReleaseVersion

    public init(version: ReleaseVersion) {
        self.version = version
    }

    /// Built from the version rather than read from the response, so the
    /// link the user follows never depends on what the API answered.
    public var releaseNotesURL: URL {
        URL(string: "https://github.com/\(UpdateChecker.repository)/releases/tag/v\(version)")!
    }
}

public enum UpdateCheckError: Error, Equatable, Sendable {
    case invalidInstalledVersion(String)
    case unexpectedStatus(Int)
    case oversizedResponse
    case malformedResponse
    case invalidTag(String)
}

/// Asks GitHub which release is the latest and whether it is newer than the
/// running app. One unauthenticated request; nothing about the Mac or its
/// sessions is sent.
public struct UpdateChecker: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public static let repository = "ixjosemi/Moonglade"
    public static let latestReleaseURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    static let maximumResponseBytes = 1_048_576

    private let transport: Transport

    public init(transport: @escaping Transport = UpdateChecker.urlSessionTransport) {
        self.transport = transport
    }

    public func availableUpdate(installedVersion: String) async throws -> AvailableUpdate? {
        guard let installed = ReleaseVersion(installedVersion) else {
            throw UpdateCheckError.invalidInstalledVersion(installedVersion)
        }
        let latest = try await latestReleaseVersion(installedVersion: installedVersion)
        return latest > installed ? AvailableUpdate(version: latest) : nil
    }

    private func latestReleaseVersion(installedVersion: String) async throws -> ReleaseVersion {
        var request = URLRequest(url: Self.latestReleaseURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // GitHub refuses requests without a User-Agent.
        request.setValue("Moonglade/\(installedVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await transport(request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
            throw UpdateCheckError.unexpectedStatus((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        guard data.count <= Self.maximumResponseBytes else {
            throw UpdateCheckError.oversizedResponse
        }
        guard let release = try? JSONDecoder().decode(LatestRelease.self, from: data) else {
            throw UpdateCheckError.malformedResponse
        }
        guard let version = ReleaseVersion(tag: release.tagName) else {
            throw UpdateCheckError.invalidTag(release.tagName)
        }
        return version
    }

    /// An ephemeral session: no cookies, no cache, nothing kept between checks.
    public static let urlSessionTransport: Transport = { request in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }
}

private struct LatestRelease: Decodable {
    let tagName: String

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
    }
}
