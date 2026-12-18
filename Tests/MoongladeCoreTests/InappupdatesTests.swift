import Foundation

import MoongladeCore

private let updatesRepository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func releaseResponse(_ body: String, status: Int = 200) -> UpdateChecker.Transport {
    { request in
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

private func expectCheckFailure(
    _ transport: @escaping UpdateChecker.Transport,
    installedVersion: String = "0.6.0",
    _ expected: UpdateCheckError
) throws {
    let checker = UpdateChecker(transport: transport)
    do {
        _ = try waitForAsync { try await checker.availableUpdate(installedVersion: installedVersion) }
        throw TestFailure.expectation("check succeeded, expected \(expected)")
    } catch let error as UpdateCheckError {
        try expect(error, equals: expected, "check failure")
    }
}

/// Runs main-actor work from the synchronous runner, which owns the main
/// thread: spin the run loop until the task has finished.
@discardableResult
private func onMainActor<Value>(_ operation: @escaping @MainActor () async -> Value) throws -> Value {
    var result: Value?
    Task { @MainActor in result = await operation() }
    let deadline = Date().addingTimeInterval(10)
    while result == nil && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    guard let result else { throw TestFailure.expectation("main-actor work timed out") }
    return result
}

func testReleaseVersionsCompareNumerically() throws {
    let version = { (text: String) throws -> ReleaseVersion in
        try ReleaseVersion(text).unwrap(or: "\(text) parses")
    }
    try expect(try version("0.10.0") > version("0.9.9"), equals: true, "0.10.0 follows 0.9.9")
    try expect(try version("0.6.1") > version("0.6.0"), equals: true, "patch follows its minor")
    try expect(try version("1.0.0") > version("0.99.99"), equals: true, "major outranks the rest")
    try expect(try ReleaseVersion(tag: "v0.7.0").unwrap(or: "tag parses").description, equals: "0.7.0", "tag drops its v")
    for invalid in ["", "development", "0.7.0-beta", "1..2", "v0.7.0", "1.0", "1.2.3.4", "1.2.3.4.5", "0.1234567", " 1.0", "1.٣"] {
        try expect(ReleaseVersion(invalid) == nil, equals: true, "\(invalid) is not a version")
    }
    try expect(ReleaseVersion(tag: "0.7.0") == nil, equals: true, "a tag needs its v")
}

func testUpdateCheckerOffersOnlyANewerRelease() throws {
    let newer = UpdateChecker(transport: releaseResponse(#"{"tag_name": "v0.7.0", "name": "Moonglade 0.7.0"}"#))
    let update = try waitForAsync { try await newer.availableUpdate(installedVersion: "0.6.0") }
    try expect(update?.version.description, equals: "0.7.0", "newer release is offered")
    try expect(update?.releaseNotesURL.absoluteString, equals: "https://github.com/ixjosemi/Moonglade/releases/tag/v0.7.0", "notes link is built from the version")
    for installed in ["0.7.0", "0.8.0"] {
        let current = try waitForAsync { try await newer.availableUpdate(installedVersion: installed) }
        try expect(current == nil, equals: true, "nothing offered to \(installed)")
    }
}

func testUpdateCheckerAsksGitHubForTheLatestReleaseAnonymously() throws {
    let recorded = AsyncTestResultBox<URLRequest>()
    let checker = UpdateChecker { request in
        recorded.store(.success(request))
        return try await releaseResponse(#"{"tag_name": "v0.6.0"}"#)(request)
    }
    _ = try waitForAsync { try await checker.availableUpdate(installedVersion: "0.6.0") }
    let request = try recorded.load().unwrap(or: "request sent").get()
    try expect(request.url?.absoluteString, equals: "https://api.github.com/repos/ixjosemi/Moonglade/releases/latest", "latest release endpoint")
    try expect(request.httpMethod ?? "GET", equals: "GET", "read-only request")
    try expect(request.value(forHTTPHeaderField: "Accept"), equals: "application/vnd.github+json", "GitHub media type")
    try expect(request.value(forHTTPHeaderField: "User-Agent"), equals: "Moonglade/0.6.0", "generic user agent")
    try expect(request.value(forHTTPHeaderField: "Accept-Language"), equals: "en", "the Mac's languages are not sent")
    try expect(request.value(forHTTPHeaderField: "Authorization") == nil, equals: true, "no credentials")
    try expect(request.httpBody == nil, equals: true, "nothing sent")
}

func testUpdateCheckerRejectsUnusableAnswers() throws {
    try expectCheckFailure(releaseResponse("{}", status: 404), .unexpectedStatus(404))
    try expectCheckFailure(releaseResponse("{}", status: 403), .unexpectedStatus(403))
    try expectCheckFailure(releaseResponse("not json"), .malformedResponse)
    try expectCheckFailure(releaseResponse(#"{"name": "no tag"}"#), .malformedResponse)
    try expectCheckFailure(releaseResponse(#"{"tag_name": "nightly"}"#), .invalidTag("nightly"))
    try expectCheckFailure(releaseResponse(#"{"tag_name": "v0.7.0-rc1"}"#), .invalidTag("v0.7.0-rc1"))
    try expectCheckFailure(releaseResponse(#"{"tag_name": "v0.7"}"#), .invalidTag("v0.7"))
    let oversized = #"{"tag_name": "v9.0.0", "body": ""# + String(repeating: "x", count: 1_048_576) + #""}"#
    try expectCheckFailure(releaseResponse(oversized), .oversizedResponse)
    try expectCheckFailure(releaseResponse(#"{"tag_name": "v0.7.0"}"#), installedVersion: "development", .invalidInstalledVersion("development"))
}

func testUpdateInstallerPinsTheSignerTheRemoteInstallerPins() throws {
    let script = try String(contentsOf: updatesRepository.appendingPathComponent("scripts/install-remote.sh"), encoding: .utf8)
    try expect(script.contains("-R='\(UpdateInstaller.publishedRequirement)'"), equals: true, "same designated requirement")
    try expect(UpdateInstaller.isPublishedBuild(at: Bundle.main.bundleURL), equals: false, "an unsigned test build is not a published build")
    try expect(UpdateInstaller.isPublishedBuild(at: URL(fileURLWithPath: "/nonexistent/Moonglade.app")), equals: false, "a missing bundle is not a published build")
}

/// Answers every request with a 200 and `bodySize` bytes, without a
/// Content-Length, so only the streamed count can enforce the bound.
private final class StubReleaseProtocol: URLProtocol {
    nonisolated(unsafe) static var bodySize = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let chunk = Data(repeating: UInt8(ascii: " "), count: 65_536)
        var sent = 0
        while sent < Self.bodySize {
            let size = min(chunk.count, Self.bodySize - sent)
            client?.urlProtocol(self, didLoad: chunk.prefix(size))
            sent += size
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

func testUpdateCheckerSessionStopsReadingPastTheBound() throws {
    let transport = UpdateChecker.sessionTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubReleaseProtocol.self]
        return configuration
    }
    let request = URLRequest(url: UpdateChecker.latestReleaseURL)
    StubReleaseProtocol.bodySize = 1_048_576
    let (data, _) = try waitForAsync { try await transport(request) }
    try expect(data.count, equals: 1_048_576, "a body at the bound is read whole")
    StubReleaseProtocol.bodySize = 1_048_577
    do {
        _ = try waitForAsync { try await transport(request) }
        throw TestFailure.expectation("read past the bound")
    } catch let error as UpdateCheckError {
        try expect(error, equals: .oversizedResponse, "streamed body over the bound")
    }
}

func testUpdatesInstallWhereTheAppInstallerPutsTheApp() throws {
    let home = URL(fileURLWithPath: "/Users/someone")
    try expect(UpdateInstaller.installDestination(homeDirectoryURL: home, applicationsAreWritable: true).path, equals: "/Applications/Moonglade.app", "writable /Applications")
    try expect(UpdateInstaller.installDestination(homeDirectoryURL: home, applicationsAreWritable: false).path, equals: "/Users/someone/Applications/Moonglade.app", "per-user fallback")
    let script = try String(contentsOf: updatesRepository.appendingPathComponent("scripts/install-app.sh"), encoding: .utf8)
    try expect(script.contains("app_destination=\"/Applications/Moonglade.app\"\nif [ ! -w \"/Applications\" ]; then\n    app_destination=\"$HOME/Applications/Moonglade.app\""), equals: true, "the same rule install-app.sh follows")

    let installed = URL(fileURLWithPath: "/Applications/Moonglade.app")
    let reason = { (bundle: String, published: Bool) in
        UpdateController.unsupportedReason(
            bundleURL: URL(fileURLWithPath: bundle),
            isPublishedBuild: published,
            installDestination: installed,
            homeDirectoryURL: home
        )
    }
    try expect(reason("/Applications/Moonglade.app", true) == nil, equals: true, "the installed copy updates")
    try expect(reason("/Applications/Moonglade.app/", true) == nil, equals: true, "a trailing slash is the same bundle")
    try expect(reason("/Applications/Moonglade.app", false)?.contains("built from source"), equals: true, "source build")
    try expect(
        reason("/Users/someone/Downloads/Moonglade.app", true),
        equals: "Updates install Moonglade in /Applications, but this copy runs from ~/Downloads, so updating would leave two copies. Move it to /Applications to update it from here.",
        "a copy elsewhere would be duplicated"
    )
}

func testBuildAppShipsTheRemoteInstallerInsideTheBundle() throws {
    let script = try String(contentsOf: updatesRepository.appendingPathComponent("scripts/build-app.sh"), encoding: .utf8)
    try expect(script.contains("/bin/cp scripts/install-remote.sh \"$bundle/Contents/Resources/install-remote.sh\""), equals: true, "remote installer is bundled")
    try expect(script.contains("\"$bundle/Contents/Resources/install-app.sh\" \"$bundle/Contents/Resources/install-remote.sh\""), equals: true, "remote installer is made executable")
    let release = try String(contentsOf: updatesRepository.appendingPathComponent(".github/workflows/release.yml"), encoding: .utf8)
    try expect(release.contains("test -x .build/Moonglade.app/Contents/Resources/install-remote.sh"), equals: true, "release verifies the bundled updater")
}

private func installerFixture(script: String?) throws -> (URL, UpdateInstaller) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let resources = directory.appendingPathComponent("Moonglade.app/Contents/Resources")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    if let script {
        try Data(script.utf8).write(to: resources.appendingPathComponent("install-remote.sh"))
    }
    let installer = UpdateInstaller(
        bundleURL: directory.appendingPathComponent("Moonglade.app"),
        logURL: directory.appendingPathComponent("update.log")
    )
    return (directory, installer)
}

func testUpdateInstallerRunsTheBundledInstallerIntoAPrivateLog() throws {
    let (directory, installer) = try installerFixture(script: "echo downloading\necho refused >&2\nexit 3\n")
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data("previous attempt\n".utf8).write(to: installer.logURL)
    let status = AsyncTestResultBox<Int32>()
    let finished = DispatchSemaphore(value: 0)
    try installer.launch { code in
        status.store(.success(code))
        finished.signal()
    }
    try expect(finished.wait(timeout: .now() + 10) == .success, equals: true, "failure reported")
    try expect(try status.load().unwrap(or: "status").get(), equals: 3, "script exit status")
    let log = try String(contentsOf: installer.logURL, encoding: .utf8)
    try expect(log, equals: "downloading\nrefused\n", "output and errors replace the previous log")
    let permissions = try FileManager.default.attributesOfItem(atPath: installer.logURL.path)[.posixPermissions] as? Int
    try expect(permissions, equals: 0o600, "log is private")
}

func testUpdateInstallerRunsDetachedFromTheAppsProcessGroup() throws {
    let (directory, installer) = try installerFixture(script: "/bin/ps -o pgid= -p $$ | tr -d ' '\necho $$\nexit 9\n")
    defer { try? FileManager.default.removeItem(at: directory) }
    let finished = DispatchSemaphore(value: 0)
    try installer.launch { _ in finished.signal() }
    try expect(finished.wait(timeout: .now() + 10) == .success, equals: true, "script finished")
    let lines = try String(contentsOf: installer.logURL, encoding: .utf8).split(separator: "\n").map(String.init)
    try expect(lines.count, equals: 2, "group and pid logged: \(lines)")
    try expect(lines[0], equals: lines[1], "the installer leads its own process group")
    try expect(lines[0] != String(getpgrp()), equals: true, "outside the app's process group")
}

func testUpdateInstallerInheritsOnlyItsStandardDescriptors() throws {
    let (directory, installer) = try installerFixture(script: "")
    defer { try? FileManager.default.removeItem(at: directory) }
    let leaked = open(directory.appendingPathComponent("open-file").path, O_WRONLY | O_CREAT, 0o600)
    try expect(leaked >= 0, equals: true, "descriptor opened without close-on-exec")
    defer { close(leaked) }
    try Data("for fd in 0 1 2 \(leaked); do test -e /dev/fd/$fd && echo open || echo closed; done\nexit 5\n".utf8)
        .write(to: installer.scriptURL)
    let finished = DispatchSemaphore(value: 0)
    try installer.launch { _ in finished.signal() }
    try expect(finished.wait(timeout: .now() + 10) == .success, equals: true, "script finished")
    let log = try String(contentsOf: installer.logURL, encoding: .utf8)
    try expect(log, equals: "open\nopen\nopen\nclosed\n", "the app's other descriptors stay behind")
}

func testRemoteInstallerBoundsItsDownloads() throws {
    let script = try String(contentsOf: updatesRepository.appendingPathComponent("scripts/install-remote.sh"), encoding: .utf8)
    let downloads = script.components(separatedBy: "/usr/bin/curl ").dropFirst()
    try expect(downloads.count, equals: 2, "archive and checksums")
    for download in downloads {
        try expect(download.contains("--connect-timeout 15 --max-time"), equals: true, "a stalled download fails")
    }
}

func testUpdateInstallerRefusesAMissingInstallerAndALinkedLog() throws {
    let (missingDirectory, missing) = try installerFixture(script: nil)
    defer { try? FileManager.default.removeItem(at: missingDirectory) }
    do {
        try missing.launch { _ in }
        throw TestFailure.expectation("launched without an installer")
    } catch let error as UpdateInstallError {
        try expect(error, equals: .installerMissing(missing.scriptURL.path), "missing installer")
    }

    let (directory, installer) = try installerFixture(script: "exit 0\n")
    defer { try? FileManager.default.removeItem(at: directory) }
    let target = directory.appendingPathComponent("elsewhere")
    try Data("keep".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: installer.logURL, withDestinationURL: target)
    do {
        try installer.launch { _ in }
        throw TestFailure.expectation("followed a linked log")
    } catch let error as UpdateInstallError {
        try expect(error, equals: .logUnavailable(installer.logURL.path), "linked log refused")
    }
    try expect(try String(contentsOf: target, encoding: .utf8), equals: "keep", "link target untouched")

    let (pipeDirectory, piped) = try installerFixture(script: "exit 0\n")
    defer { try? FileManager.default.removeItem(at: pipeDirectory) }
    try expect(mkfifo(piped.logURL.path, 0o600), equals: 0, "pipe at the log path")
    do {
        try piped.launch { _ in }
        throw TestFailure.expectation("wrote the log into a pipe")
    } catch let error as UpdateInstallError {
        try expect(error, equals: .logUnavailable(piped.logURL.path), "a pipe is not a log")
    }
}

final class InstallerLaunchProbe: @unchecked Sendable {
    var launches = 0
    var failure: (@Sendable (Int32) -> Void)?
    var error: Error?

    func launch(_ onFailure: @escaping @Sendable (Int32) -> Void) throws {
        launches += 1
        if let error { throw error }
        failure = onFailure
    }
}

final class TestClock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

@MainActor
private func updateController(
    _ transport: @escaping UpdateChecker.Transport,
    isSupported: Bool = true,
    probe: InstallerLaunchProbe = InstallerLaunchProbe(),
    clock: TestClock = TestClock()
) -> UpdateController {
    UpdateController(
        installedVersion: "0.6.0",
        unsupportedReason: isSupported ? nil : "built from source",
        checker: UpdateChecker(transport: transport),
        logPath: "~/.moonglade/update.log",
        now: { clock.now },
        launchInstaller: probe.launch
    )
}

func testUpdateControllerReportsWhatTheCheckFound() throws {
    let found = try onMainActor { () -> UpdateController.Status in
        let controller = updateController(releaseResponse(#"{"tag_name": "v0.7.0"}"#))
        await controller.check()
        return controller.status
    }
    try expect(found, equals: .available(AvailableUpdate(version: ReleaseVersion("0.7.0")!)), "update found")
    let current = try onMainActor { () -> UpdateController.Status in
        let controller = updateController(releaseResponse(#"{"tag_name": "v0.6.0"}"#))
        await controller.check()
        return controller.status
    }
    try expect(current, equals: .upToDate, "already current")
    let unreachable = try onMainActor { () -> UpdateController.Status in
        let controller = updateController { _ in throw URLError(.notConnectedToInternet) }
        await controller.check()
        return controller.status
    }
    try expect(unreachable, equals: .failed("Could not reach GitHub to check for updates."), "offline")
    let limited = try onMainActor { () -> UpdateController.Status in
        let controller = updateController(releaseResponse("{}", status: 403))
        await controller.check()
        return controller.status
    }
    try expect(limited, equals: .failed("GitHub is limiting update checks from this network. Try again later."), "rate limited")
    let unreadable = try onMainActor { () -> UpdateController.Status in
        let controller = updateController(releaseResponse(#"{"tag_name": "nightly"}"#))
        await controller.check()
        return controller.status
    }
    try expect(unreadable, equals: .failed("GitHub's answer did not name a release Moonglade can install."), "unusable answer")
}

func testUpdateControllerNeverChecksFromASourceBuild() throws {
    let requests = TestCounter()
    let status = try onMainActor { () -> UpdateController.Status in
        let controller = updateController({ request in
            requests.increment()
            return try await releaseResponse(#"{"tag_name": "v0.7.0"}"#)(request)
        }, isSupported: false)
        await controller.check()
        controller.install()
        return controller.status
    }
    try expect(status, equals: .idle, "source builds stay idle")
    try expect(requests.read(), equals: 0, "no request from a source build")
    let running = try onMainActor { () -> (Bool, String) in
        let controller = UpdateController.forRunningApp()
        return (controller.isSupported, controller.installedVersion)
    }
    try expect(running.0, equals: false, "the unsigned test runner is a source build")
    try expect(running.1, equals: "development", "no bundle version outside the app")
}

func testUpdateControllerChecksAutomaticallyOnlyWhenTurnedOn() throws {
    let suite = "moonglade-tests-\(UUID().uuidString)"
    let defaults = try UserDefaults(suiteName: suite).unwrap(or: "defaults suite")
    defer { defaults.removePersistentDomain(forName: suite) }
    let requests = TestCounter()
    let transport: UpdateChecker.Transport = { request in
        requests.increment()
        return try await releaseResponse(#"{"tag_name": "v0.7.0"}"#)(request)
    }
    let off = try onMainActor { () -> UpdateController.Status in
        let controller = updateController(transport)
        await controller.checkIfAutomatic(defaults: defaults)
        return controller.status
    }
    try expect(off, equals: .idle, "off by default")
    try expect(requests.read(), equals: 0, "no connection while off")
}

func testUpdateControllerChecksAutomaticallyOnceADayAndRetriesFailures() throws {
    let suite = "moonglade-tests-\(UUID().uuidString)"
    let defaults = try UserDefaults(suiteName: suite).unwrap(or: "defaults suite")
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: UpdateController.automaticChecksDefaultsKey)
    let clock = TestClock()
    let answer = AnswerScript()
    let transport: UpdateChecker.Transport = { request in
        try await answer.next()(request)
    }
    let controller = try onMainActor { updateController(transport, clock: clock) }
    let status = { (step: String) throws -> UpdateController.Status in
        try onMainActor { () -> UpdateController.Status in
            await controller.checkIfAutomatic(defaults: defaults)
            return controller.status
        }
    }

    answer.queue { _ in throw URLError(.notConnectedToInternet) }
    try expect(try status("login, offline"), equals: .idle, "a background failure stays out of Settings")
    clock.now += UpdateController.automaticCheckPollInterval
    answer.queue(releaseResponse(#"{"tag_name": "v0.7.0"}"#))
    try expect(try status("retry"), equals: .available(AvailableUpdate(version: ReleaseVersion("0.7.0")!)), "retried at the next poll")
    clock.now += UpdateController.automaticCheckPollInterval
    try expect(try status("same day"), equals: .available(AvailableUpdate(version: ReleaseVersion("0.7.0")!)), "no second check the same day")
    try expect(answer.served, equals: 2, "one request per poll until a check completes")
    clock.now += UpdateController.checkInterval
    answer.queue { _ in throw URLError(.timedOut) }
    try expect(try status("next day, offline"), equals: .available(AvailableUpdate(version: ReleaseVersion("0.7.0")!)), "a failed check keeps the update it found")
    clock.now += UpdateController.automaticCheckPollInterval
    answer.queue(releaseResponse(#"{"tag_name": "v0.8.0"}"#))
    try expect(try status("next day"), equals: .available(AvailableUpdate(version: ReleaseVersion("0.8.0")!)), "a newer release replaces the one offered")
}

/// Hands out queued answers in order, one per request.
final class AnswerScript: @unchecked Sendable {
    private var answers: [UpdateChecker.Transport] = []
    private(set) var served = 0
    private let lock = NSLock()

    func queue(_ answer: @escaping UpdateChecker.Transport) {
        lock.withLock { answers.append(answer) }
    }

    func next() throws -> UpdateChecker.Transport {
        try lock.withLock {
            guard !answers.isEmpty else { throw TestFailure.expectation("unexpected request") }
            served += 1
            return answers.removeFirst()
        }
    }
}

func testUpdateControllerInstallsOnlyAFoundUpdateAndReportsFailure() throws {
    let probe = InstallerLaunchProbe()
    let controller = try onMainActor { () -> UpdateController in
        let controller = updateController(releaseResponse(#"{"tag_name": "v0.6.0"}"#), probe: probe)
        await controller.check()
        controller.install()
        return controller
    }
    try expect(probe.launches, equals: 0, "nothing to install while up to date")

    let installing = try onMainActor { () -> (UpdateController.Status, UpdateController) in
        let controller = updateController(releaseResponse(#"{"tag_name": "v0.7.0"}"#), probe: probe)
        await controller.check()
        controller.install()
        controller.install()
        await controller.check()
        return (controller.status, controller)
    }
    try expect(installing.0, equals: .installing, "installing, and a check does not interrupt it")
    try expect(probe.launches, equals: 1, "one installer at a time")
    probe.failure?(1)
    let failed = try onMainActor { () -> UpdateController.Status in
        await Task.yield()
        return installing.1.status
    }
    try expect(failed, equals: .failed("The update did not install. Details are in ~/.moonglade/update.log."), "failure points at the log")
    _ = controller

    probe.error = UpdateInstallError.installerMissing("/missing")
    let unstartable = try onMainActor { () -> UpdateController.Status in
        let controller = updateController(releaseResponse(#"{"tag_name": "v0.7.0"}"#), probe: probe)
        await controller.check()
        controller.install()
        return controller.status
    }
    try expect(unstartable, equals: .failed("Could not start the update."), "launch error reported")
}
