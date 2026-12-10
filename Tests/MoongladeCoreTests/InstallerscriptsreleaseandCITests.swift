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

