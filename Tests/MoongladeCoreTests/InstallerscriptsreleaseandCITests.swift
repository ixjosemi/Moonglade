import Foundation

private let releaseRepository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let releaseRequirement = "identifier \"com.moonglade.app\" and certificate leaf = H\"b5938e7ec9cccdf6e3de22e047cc1b961a0fe1b1\""

private final class InstallerScriptFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var environment: [String: String] = ["PATH": "/usr/bin:/bin"]

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        environment["HOME"] = directory.appendingPathComponent("home").path
        environment["FIXTURE"] = directory.path
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    @discardableResult
    func write(_ path: String, _ contents: String, executable: Bool = false) throws -> URL {
        let url = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        if executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        return url
    }

    func script(_ name: String, tools: [String: String]) throws -> URL {
        var source = try String(contentsOf: releaseRepository.appendingPathComponent("scripts/\(name)"), encoding: .utf8)
        source = source.replacingOccurrences(of: "/Applications", with: directory.appendingPathComponent("Applications").path)
        for (command, body) in tools {
            let tool = try write("tools/\(URL(fileURLWithPath: command).lastPathComponent)", "#!/bin/sh\nset -eu\n\(body)\n", executable: true)
            source = source.replacingOccurrences(of: command, with: tool.path)
        }
        return try write("scripts/\(name)", source, executable: true)
    }

    func run(_ executable: URL, arguments: [String] = [], currentDirectory: URL? = nil) throws -> (Int32, String) {
        let output = try write("output-\(UUID().uuidString)", "")
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = currentDirectory ?? directory
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning && Date() < deadline { usleep(10_000) }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            throw TestFailure.expectation("script timed out: \(executable.lastPathComponent)")
        }
        process.waitUntilExit()
        return (process.terminationStatus, try String(contentsOf: output, encoding: .utf8))
    }

    func read(_ path: String) throws -> String {
        try String(contentsOf: directory.appendingPathComponent(path), encoding: .utf8)
    }
}

private func remoteInstallerFixture() throws -> (InstallerScriptFixture, URL) {
    let fixture = try InstallerScriptFixture()
    let installer = "#!/bin/sh\nprintf installed > \"$FIXTURE/installed\"\nexit \"${INSTALL_STATUS:-0}\"\n"
    try fixture.write("payload/Contents/Resources/install-app.sh", installer, executable: true)
    let script = try fixture.script("install-remote.sh", tools: [
        "/usr/bin/uname": "echo Darwin", // An architecture query deliberately cannot return arm64.
        "/usr/sbin/sysctl": "test \"$*\" = '-n hw.optional.arm64'; echo \"${ARM64:-1}\"",
        "/usr/bin/sw_vers": "echo 14.0",
        "/usr/bin/mktemp": "mkdir -p \"$FIXTURE/download\"; echo \"$FIXTURE/download\"",
        "/usr/bin/curl": "while [ \"$1\" != -o ]; do shift; done; printf 'digest  Moonglade-arm64.zip\\n' > \"$2\"",
        "/usr/bin/shasum": "echo 'digest  archive'",
        "/usr/bin/ditto": "mkdir -p \"$4\"; cp -R \"$FIXTURE/payload\" \"$4/Moonglade.app\"",
        "/usr/bin/codesign": """
            printf '%s\\n' "$@" > "$FIXTURE/signature-arguments"
            for argument do
                if [ "$argument" = '-R=\(releaseRequirement)' ]; then
                    exit "${SIGNATURE_STATUS:-0}"
                fi
            done
            exit 8
            """,
        "/usr/bin/defaults": "echo 0.5.0",
    ])
    return (fixture, script)
}

func testRemoteInstallerPinsSignerSupportsRosettaAndCleansUp() throws {
    let (fixture, script) = try remoteInstallerFixture()
    let (status, output) = try fixture.run(script)
    try expect(status, equals: 0, "Rosetta install with the pinned signer: \(output)")
    try expect(try fixture.read("installed"), equals: "installed", "verified installer ran")
    try expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("download").path), equals: false, "EXIT removes download")
    try expect(try fixture.read("signature-arguments").contains("-R=\(releaseRequirement)"), equals: true, "exact designated requirement")
}

func testRemoteInstallerRejectsOtherSignersAndCleansFailedInstalls() throws {
    for (variable, value, shouldInstall) in [("SIGNATURE_STATUS", "9", false), ("INSTALL_STATUS", "7", true), ("ARM64", "0", false)] {
        let (fixture, script) = try remoteInstallerFixture()
        fixture.environment[variable] = value
        let (status, _) = try fixture.run(script)
        try expect(status != 0, equals: true, "\(variable) must fail")
        try expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("installed").path), equals: shouldInstall, "unverified payload never runs")
        try expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("download").path), equals: false, "failure removes download")
    }
}

func testRemoteInstallerWaitsForTheWholeScriptBeforeExecuting() throws {
    let (fixture, script) = try remoteInstallerFixture()
    let source = try String(contentsOf: script, encoding: .utf8)
    let prefix = source.split(separator: "\n", omittingEmptySubsequences: false).dropLast(2).joined(separator: "\n") + "\n"
    let incomplete = try fixture.write("without-main.sh", prefix, executable: true)
    let (status, _) = try fixture.run(incomplete)
    try expect(status, equals: 0, "definitions without the final main call are valid")
    try expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("installed").path), equals: false, "body did not run before final line")
}

func testRunnerFiltersAndReportsTimings() throws {
    let fixture = try InstallerScriptFixture()
    let binary = URL(fileURLWithPath: CommandLine.arguments[0])
    let (status, output) = try fixture.run(binary, arguments: ["--filter", "CLI parses doctor command"])
    try expect(status, equals: 0, "filtered runner: \(output)")
    try expect(output.components(separatedBy: "RUN: ").count - 1, equals: 1, "exactly one matching test")
    try expect(output.contains("PASS: CLI parses doctor command ("), equals: true, "duration after test name")
    let (invalidStatus, _) = try fixture.run(binary, arguments: ["--filter"])
    try expect(invalidStatus, equals: 2, "missing filter rejected")
    let (emptyStatus, _) = try fixture.run(binary, arguments: ["--filter", "no-such-test-\(UUID().uuidString)"])
    try expect(emptyStatus, equals: 2, "empty selection cannot pass silently")
}

func testRunnerContinuesAfterFailuresAndNamesThem() throws {
    let fixture = try InstallerScriptFixture()
    let (status, output) = try fixture.run(URL(fileURLWithPath: CommandLine.arguments[0]), arguments: ["--runner-probe", "failures"])
    try expect(status, equals: 1, "failed suite exits nonzero")
    try expect(output.contains("FAIL: probe failure:"), equals: true, "failure names the test")
    try expect(output.contains("PASS: probe success ("), equals: true, "later tests still execute")
}

func testRunnerWatchdogNamesTheHangingTest() throws {
    let fixture = try InstallerScriptFixture()
    let (status, output) = try fixture.run(URL(fileURLWithPath: CommandLine.arguments[0]), arguments: ["--runner-probe", "hang"])
    try expect(status != 0, equals: true, "watchdog aborts")
    try expect(output.contains("RUN: probe hang"), equals: true, "RUN survives a crash through redirected stdout")
    try expect(output.contains("HANG: probe hang"), equals: true, "watchdog names hung test")
}

func testTestProcessDeadlineTerminatesStubbornHelpers() throws {
    let fixture = try InstallerScriptFixture()
    let (status, output) = try fixture.run(URL(fileURLWithPath: CommandLine.arguments[0]), arguments: ["--runner-probe", "process-timeout"])
    try expect(status, equals: 0, "helper deadline probe: \(output)")
    try expect(output.contains("helper deadline enforced"), equals: true, "deadline throws after terminating stubborn helper")
}

