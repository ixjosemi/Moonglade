import Foundation

import MoongladeCore

// The landing page is a hand-written HTML file and scripts/build-site.sh is what
// publishes it. These tests pin the properties of both that a browser or the
// deploy would otherwise only reveal after merge.

private func landingPageRepositoryRoot() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

private func landingPageSource() throws -> String {
    try String(
        contentsOf: landingPageRepositoryRoot().appendingPathComponent("docs/index.html"),
        encoding: .utf8
    )
}

private struct LandingPageBuild {
    let status: Int32
    let output: String
    let page: String?
}

/// build-site.sh resolves everything relative to its own location, so the test
/// stages a private tree whose files link back to the real ones and carries its
/// own Info.plist: the version under test is chosen here, and nothing is
/// written into the repository.
private func buildLandingPage(plistVersion: String?, page: String? = nil) throws -> LandingPageBuild {
    let fileManager = FileManager.default
    let root = landingPageRepositoryRoot()
    let staged = fileManager.temporaryDirectory
        .appendingPathComponent("moonglade-site-\(UUID().uuidString)", isDirectory: true)
    defer { try? fileManager.removeItem(at: staged) }

    for directory in ["scripts", "config", "docs", "Sources/MoongladeCore/Resources"] {
        try fileManager.createDirectory(
            at: staged.appendingPathComponent(directory),
            withIntermediateDirectories: true
        )
    }
    let links = [
        "scripts/build-site.sh", "scripts/install-remote.sh",
        "assets", "Sources/MoongladeCore/Resources/icons",
    ] + (page == nil ? ["docs/index.html"] : [])
    if let page {
        try page.write(
            to: staged.appendingPathComponent("docs/index.html"),
            atomically: true,
            encoding: .utf8
        )
    }
    for relativePath in links {
        try fileManager.createSymbolicLink(
            at: staged.appendingPathComponent(relativePath),
            withDestinationURL: root.appendingPathComponent(relativePath)
        )
    }
    let versionEntry = plistVersion.map {
        "<key>CFBundleShortVersionString</key>\n<string>\($0)</string>\n"
    } ?? ""
    try "<plist><dict>\n\(versionEntry)</dict></plist>\n".write(
        to: staged.appendingPathComponent("config/Info.plist"),
        atomically: true,
        encoding: .utf8
    )

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [staged.appendingPathComponent("scripts/build-site.sh").path]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()

    let page = try? String(
        contentsOf: staged.appendingPathComponent("_site/index.html"),
        encoding: .utf8
    )
    return LandingPageBuild(status: process.terminationStatus, output: output, page: page)
}

private func landingPageDeclarations(in css: String, pattern: String) throws -> [String] {
    let expression = try NSRegularExpression(pattern: pattern)
    let range = NSRange(css.startIndex..., in: css)
    return expression.matches(in: css, range: range).compactMap { match in
        Range(match.range(at: 1), in: css).map { String(css[$0]) }
    }
}

func testBuiltLandingPageDropsSourceCommentsAndKeepsTheRest() throws {
    let source = try landingPageSource()
    try expect(source.contains("<!--") && source.contains("/*"), equals: true, "source page is commented")

    let build = try buildLandingPage(plistVersion: "9.8.7")
    try expect(build.status, equals: 0, "build exit status (\(build.output))")
    let page = try require(build.page, "built page")

    try expect(page.contains("<!--"), equals: false, "built page has no HTML comments")
    try expect(page.contains("/*") || page.contains("*/"), equals: false, "built page has no CSS comments")
    try expect(page.contains("__VERSION__"), equals: false, "version placeholder is substituted")
    try expect(page.contains(">v9.8.7</a>"), equals: true, "version from the plist is written in")
    let hero = try require(
        page.components(separatedBy: "<header").dropFirst().first?.components(separatedBy: "</header>").first,
        "page introduction"
    )
    try expect(hero.contains("captures/panel.webp"), equals: true, "the phone shows the session panel")
    let template = try require(
        hero.components(separatedBy: "<template").dropFirst().first?.components(separatedBy: "</template>").first,
        "desktop demo template"
    )
    try expect(template.contains("demo/moonglade-demo.mp4"), equals: true, "load video only on desktop")
    try expect(
        page.contains("(min-width: 960px) and (hover: hover) and (pointer: fine)"),
        equals: true, "require a wide viewport and a fine hovering pointer for the demo"
    )
    try expect(page.contains("if (!desktop.matches)"), equals: true, "other devices keep the still")
    try expect(hero.contains("moonglade-demo-square"), equals: false, "no mobile video")
    try expect(page.components(separatedBy: "curl -fsSL").count - 1, equals: 1, "one install command")
    try expect(page.contains("<!DOCTYPE html>"), equals: true, "doctype survives")
    try expect(page.contains("feTurbulence"), equals: true, "noise data URI survives")
    try expect(page.contains("(function copy()"), equals: true, "scripts survive")
    try expect(page.contains("</html>"), equals: true, "document is complete")
}

func testBuildSiteStripsCSSCommentsOnlyInsideStyleBlocks() throws {
    let page = """
    <!DOCTYPE html>
    <style>
      /* a comment on its own line */
      a { color: red; /* inline */ }
    </style>
    <script>const shots = 'assets/*.webp';</script>
    <style>b { color: blue; } /* trailing */</style>
    <script>const glob = '*/';</script>
    """
    let build = try buildLandingPage(plistVersion: "1.2.3", page: page)
    try expect(build.status, equals: 0, "build exit status (\(build.output))")
    let built = try require(build.page, "built page")

    try expect(built.contains("const shots = 'assets/*.webp';"), equals: true, "a /* inside a script survives: \(built)")
    try expect(built.contains("const glob = '*/';"), equals: true, "a */ inside a script survives: \(built)")
    try expect(built.contains("b { color: blue; }"), equals: true, "CSS between scripts survives: \(built)")
    try expect(built.contains("a { color: red;  }"), equals: true, "inline CSS comment is dropped: \(built)")
    for comment in ["a comment on its own line", "inline", "trailing"] {
        try expect(built.contains(comment), equals: false, "CSS comment '\(comment)' is dropped: \(built)")
    }
}

func testBuildSiteStillRejectsAMissingVersion() throws {
    let build = try buildLandingPage(plistVersion: nil)
    try expect(build.status != 0, equals: true, "build fails without a version")
    try expect(
        build.output.contains("no CFBundleShortVersionString"),
        equals: true,
        "failure names the missing key: \(build.output)"
    )
}

func testLandingPageBlocksEveryOutboundFetch() throws {
    let source = try landingPageSource()
    let policies = try landingPageDeclarations(
        in: source,
        pattern: "<meta http-equiv=\"Content-Security-Policy\" content=\"([^\"]*)\""
    )
    try expect(policies.count, equals: 1, "one Content-Security-Policy meta")
    let policy = policies[0]
    let media = policy.components(separatedBy: ";")
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { $0.hasPrefix("media-src") }
    try expect(media, equals: ["media-src 'self'"], "the demo can load only from this site")

    for directive in [
        "default-src 'none'", "img-src 'self' data:", "style-src 'unsafe-inline'",
        "script-src 'unsafe-inline'", "base-uri 'none'", "form-action 'none'",
    ] {
        try expect(policy.contains(directive), equals: true, "policy has \(directive): \(policy)")
    }
    for forbidden in ["unsafe-eval", "connect-src", "font-src", "https:", "http:", "*"] {
        try expect(policy.contains(forbidden), equals: false, "policy omits \(forbidden): \(policy)")
    }

    let policyOffset = try require(source.range(of: "Content-Security-Policy")?.lowerBound, "policy position")
    let firstScript = try require(source.range(of: "<script")?.lowerBound, "first script")
    let firstLink = try require(source.range(of: "<link")?.lowerBound, "first link")
    try expect(policyOffset < firstScript, equals: true, "policy precedes the first script")
    try expect(policyOffset < firstLink, equals: true, "policy precedes the first link")
}

func testLandingPageAnchorJumpsClearTheFixedNav() throws {
    let source = try landingPageSource()
    let paddings = try landingPageDeclarations(
        in: source,
        pattern: "html\\s*\\{[^}]*scroll-padding-top:\\s*(\\d+)px"
    )
    try expect(paddings.count, equals: 1, "html declares scroll-padding-top")
    // The desktop nav is 56px tall and the phone capsule reaches 64px.
    try expect((Int(paddings[0]) ?? 0) >= 64, equals: true, "scroll padding clears the 64px capsule")
}

func testLandingPageFadesThePanelOnlyWhereTheScreenCropsIt() throws {
    let source = try landingPageSource()
    // Narrow containers enlarge the capture to keep the session titles readable.
    let parts = source.components(separatedBy: "@container (max-width: 599.98px)")
    try expect(parts.count, equals: 2, "one container query at the 600px crop threshold")
    try expect(
        parts[0].contains("100cqw"),
        equals: false,
        "no panel fade outside the container query"
    )
    try expect(
        parts[1].contains("mask-image: linear-gradient(90deg, #000 calc(100cqw - 56px), transparent 100cqw)"),
        equals: true,
        "the crop threshold's container query carries the edge fade"
    )
}

func testLandingPageDeclaresNoUnusedCustomProperty() throws {
    let source = try landingPageSource()
    let declared = Set(try landingPageDeclarations(in: source, pattern: "(--[a-z][a-z0-9-]*)\\s*:"))
    try expect(declared.isEmpty, equals: false, "custom properties are declared")
    try expect(landingPageUnusedCustomProperties(in: source), equals: [], "custom properties declared but never read")
}

func testUnusedCustomPropertyCheckIsNotFooledByALongerName() throws {
    let css = ":root { --glass: 1; --glass-rgb: 2; --tint: 3; } a { b: var(--glass-rgb); c: var(--tint , red); }"
    try expect(landingPageUnusedCustomProperties(in: css), equals: ["--glass"], "--glass is unused")
}

func testLandingPageQuitsTheAppAndAgentsBeforeUninstalling() throws {
    let source = try landingPageSource()
    let answer = try require(
        source.components(separatedBy: "How do I check it or uninstall it?").dropFirst().first?
            .components(separatedBy: "</details>").first,
        "uninstall answer"
    )
    // The app and loaded agent plugins write to ~/.moonglade/state, so quitting
    // them after uninstall would leave the state it just removed recreated.
    let quit = try require(answer.range(of: "quit Moonglade and any running agents")?.lowerBound, "quit step: \(answer)")
    let uninstall = try require(answer.range(of: "moonglade uninstall</code>")?.lowerBound, "uninstall step: \(answer)")
    try expect(quit < uninstall, equals: true, "quit comes before uninstall: \(answer)")
}

/// A property counts as read only where var( names it in full, followed by its
/// fallback comma or the closing parenthesis, so --glass is not read by
/// var(--glass-rgb).
private func landingPageUnusedCustomProperties(in source: String) throws -> [String] {
    let declared = Set(try landingPageDeclarations(in: source, pattern: "(--[a-z][a-z0-9-]*)\\s*:"))
    let range = NSRange(source.startIndex..., in: source)
    return try declared.filter { name in
        let read = try NSRegularExpression(pattern: "var\\(\(NSRegularExpression.escapedPattern(for: name))\\s*[,)]")
        return read.firstMatch(in: source, range: range) == nil
    }.sorted()
}

private func require<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw TestFailure.expectation("\(message): missing") }
    return value
}
