import Foundation

import MoongladeCore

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

private func appInstallerFixture() throws -> (InstallerScriptFixture, URL, URL) {
    let fixture = try InstallerScriptFixture()
    try fixture.write("Applications/Moonglade.app/old", "old app")
    try fixture.write("payload/Contents/MacOS/Moonglade", "#!/bin/sh\nexit 0\n", executable: true)
    try fixture.write("payload/Contents/Resources/bin/moonglade", """
        #!/bin/sh
        case "$1" in
            install)
                echo hooks >> "$FIXTURE/events"
                if [ "${HOOK_STATUS:-0}" != 0 ]; then echo 'moonglade: refusing to edit settings.json: duplicate key "hooks"' >&2; fi
                exit "${HOOK_STATUS:-0}"
                ;;
            doctor)
                echo doctor >> "$FIXTURE/events"
                case "${DOCTOR_RESULT:-healthy}" in
                    foreign) echo '✗ Codex notify: ~/.codex/config.toml points notify at other, which does not forward to ours — add our script to that tool’s notify chain'; exit 1 ;;
                    broken) echo '✗ state directory: missing'; exit 1 ;;
                    mixed) echo '✗ Codex notify: config points notify at other, which does not forward to ours'; echo '✗ state directory: missing'; exit 1 ;;
                    recorded) cat "$FIXTURE/doctor-report"; exit 1 ;;
                    unreadable) echo 'moonglade: could not read state document claude-1.json' >&2; exit 1 ;;
                esac
                echo '✓ healthy'
                ;;
        esac
        """, executable: true)
    let script = try fixture.script("install-app.sh", tools: [
        "/usr/bin/pgrep": """
            printf '%s\\n' "$*" >> "$FIXTURE/process-arguments"
            test "$*" = "-U $(id -u) -x Moonglade" || exit 9
            test -f "$FIXTURE/running" || exit 1
            echo 123
            """,
        "/usr/bin/pkill": """
            printf '%s\\n' "$*" >> "$FIXTURE/process-arguments"
            test "$*" = "-U $(id -u) -x Moonglade" || exit 9
            rm "$FIXTURE/running"
            """,
        "/usr/bin/ditto": """
            echo copy >> "$FIXTURE/events"
            test "${COPY_STATUS:-0}" = 0 || exit 1
            cp -R "$1/." "$2"
            """,
        "/usr/bin/open": "echo launch >> \"$FIXTURE/events\"; touch \"$FIXTURE/running\"",
        "/bin/mv": """
            echo x >> "$FIXTURE/moves"
            call=$(wc -l < "$FIXTURE/moves" | tr -d ' ')
            case " ${MOVE_FAILS:-} " in *" $call "*) exit 1 ;; esac
            mv "$@"
            """,
    ])
    return (fixture, script, fixture.directory.appendingPathComponent("payload"))
}

func testAppInstallerPreservesTheOldBundleWhenCopyFails() throws {
    let (fixture, script, bundle) = try appInstallerFixture()
    fixture.environment["COPY_STATUS"] = "1"
    let (status, _) = try fixture.run(script, arguments: [bundle.path])
    try expect(status != 0, equals: true, "failed copy fails installation")
    try expect(try fixture.read("Applications/Moonglade.app/old"), equals: "old app", "previous app survives ditto failure")
}

/// The replace moves the installed app aside (call 1), the new one in
/// (call 2), and on failure the old one back (call 3).
func testAppInstallerReopensTheAppItStoppedWhenReplacingFails() throws {
    for wasRunning in [true, false] {
        let (fixture, script, bundle) = try appInstallerFixture()
        fixture.environment["MOVE_FAILS"] = "1"
        if wasRunning { try fixture.write("running", "123") }
        let (status, output) = try fixture.run(script, arguments: [bundle.path])
        try expect(status != 0, equals: true, "failed replace fails installation: \(output)")
        try expect(try fixture.read("Applications/Moonglade.app/old"), equals: "old app", "previous app stays installed")
        let events = (try? fixture.read("events")) ?? ""
        try expect(events.contains("launch"), equals: wasRunning, "running \(wasRunning): reopened only what it stopped")
        try expect(output.contains("Reopening"), equals: wasRunning, "the reopen is reported")
    }
}

func testAppInstallerRestoresAndReopensThePreviousApp() throws {
    let (fixture, script, bundle) = try appInstallerFixture()
    fixture.environment["MOVE_FAILS"] = "2"
    try fixture.write("running", "123")
    let (status, output) = try fixture.run(script, arguments: [bundle.path])
    try expect(status != 0, equals: true, "failed replace fails installation: \(output)")
    try expect(try fixture.read("Applications/Moonglade.app/old"), equals: "old app", "previous app restored in place")
    try expect(output.contains("Reopening \(fixture.directory.appendingPathComponent("Applications/Moonglade.app").path)."), equals: true, "the restored app is reopened")
}

func testAppInstallerReopensThePreviousAppItCouldNotRestore() throws {
    let (fixture, script, bundle) = try appInstallerFixture()
    fixture.environment["MOVE_FAILS"] = "2 3"
    try fixture.write("running", "123")
    let (status, output) = try fixture.run(script, arguments: [bundle.path])
    try expect(status != 0, equals: true, "failed restore fails installation: \(output)")
    let applications = fixture.directory.appendingPathComponent("Applications")
    let kept = try FileManager.default.contentsOfDirectory(atPath: applications.path).filter { $0.hasPrefix(".moonglade-install.") }
    try expect(kept.count, equals: 1, "staging kept for recovery")
    let previous = applications.appendingPathComponent("\(kept[0])/previous.app")
    try expect(try String(contentsOf: previous.appendingPathComponent("old"), encoding: .utf8), equals: "old app", "previous app kept")
    try expect(output.contains("Reopening \(previous.path)."), equals: true, "the kept previous app is reopened")
    try expect(try fixture.read("events").contains("launch"), equals: true, "the user is not left without the app")
}

func testAppInstallerSupportsSelfInstallAndScopesProcessesToTheUser() throws {
    let (fixture, script, bundle) = try appInstallerFixture()
    let destination = fixture.directory.appendingPathComponent("Applications/Moonglade.app")
    try FileManager.default.removeItem(at: destination)
    try FileManager.default.copyItem(at: bundle, to: destination)
    try fixture.write("running", "123")
    let (status, output) = try fixture.run(script, arguments: [destination.path])
    try expect(status, equals: 0, "same-bundle install: \(output)")
    try expect(try fixture.read("events").contains("copy"), equals: false, "same source and destination skip copying")
    try expect(try fixture.read("process-arguments").split(separator: "\n").allSatisfy { $0.hasPrefix("-U \(getuid()) -x Moonglade") }, equals: true, "all process operations scoped by UID")
    try expect(output.contains("opencode service restart"), equals: true, "current restart command")
    try expect(output.contains("All good."), equals: true, "a healthy install says so")
}

func testAppInstallerLaunchesDespiteHookFailure() throws {
    let (fixture, script, bundle) = try appInstallerFixture()
    fixture.environment["HOOK_STATUS"] = "1"
    let (status, output) = try fixture.run(script, arguments: [bundle.path])
    try expect(status != 0, equals: true, "hook failure still reported: \(output)")
    try expect(try fixture.read("events").contains("launch"), equals: true, "app launches despite hook refusal")
    try expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("Applications/Moonglade.app/old").path), equals: false, "successful staging replaces old bundle")
}

func testAppInstallerTreatsOnlyPreservedForeignNotifyAsAdvisory() throws {
    for (result, expectedStatus): (String, Int32) in [("foreign", 0), ("broken", 1), ("mixed", 1)] {
        let (fixture, script, bundle) = try appInstallerFixture()
        fixture.environment["DOCTOR_RESULT"] = result
        let (status, output) = try fixture.run(script, arguments: [bundle.path])
        try expect(status, equals: expectedStatus, "doctor \(result): \(output)")
        try expect(try fixture.read("events").contains("launch"), equals: true, "app remains available")
        if result == "foreign" {
            try expect(output.contains("All good."), equals: false, "foreign notify needs manual action")
        }
    }
}

func testBuildAppUsesRepositoryRootAndSignsTheCLIExplicitly() throws {
    let fixture = try InstallerScriptFixture()
    for path in ["config/Info.plist", "config/AppIcon.icns", "products/MoongladeApp", "products/moonglade"] {
        try fixture.write(path, "fixture")
    }
    for path in ["Moonglade_MoongladeCore.bundle", "Moonglade_MoongladeApp.bundle"] {
        try fixture.write("products/\(path)/resource", "resource")
    }
    try fixture.write("scripts/install-app.sh", "#!/bin/sh\nexit 0\n", executable: true)
    try fixture.write("scripts/install-remote.sh", "#!/bin/sh\nexit 0\n", executable: true)
    let swift = try fixture.write("tools/swift", "#!/bin/sh\npwd >> \"$FIXTURE/build-directories\"\ncase \"$*\" in *--show-bin-path*) echo \"$FIXTURE/products\";; esac\n", executable: true)
    fixture.environment["PATH"] = swift.deletingLastPathComponent().path + ":/usr/bin:/bin"
    fixture.environment["MOONGLADE_SIGN_IDENTITY"] = "stable identity"
    let script = try fixture.script("build-app.sh", tools: ["/usr/bin/codesign": "printf '%s\\n' \"$*\" >> \"$FIXTURE/signatures\""])
    try fixture.write("outside/sentinel", "outside")
    let (status, output) = try fixture.run(script, currentDirectory: fixture.directory.appendingPathComponent("outside"))
    try expect(status, equals: 0, "packaging from outside repo: \(output)")
    let signatures = try fixture.read("signatures").split(separator: "\n")
    try expect(signatures.count, equals: 2, "CLI then app signed explicitly")
    try expect(signatures.first?.contains("Contents/Resources/bin/moonglade"), equals: true, "inner CLI signed first")
    try expect(signatures.first?.contains("--identifier com.moonglade.cli"), equals: true, "CLI identity survives rebuilds")
    try expect(signatures.allSatisfy { $0.contains("--sign stable identity") && !$0.contains("--deep") }, equals: true, "same identity without deep signing")
}

func testReleaseWorkflowValidatesBeforeSigningAndPublishesAfterUpload() throws {
    let source = try String(contentsOf: releaseRepository.appendingPathComponent(".github/workflows/release.yml"), encoding: .utf8)
    for requirement in ["tags: ['v*']", "group: release-", "cancel-in-progress: false", "ref: refs/tags/", "persist-credentials: false", "DESIGNATED_REQUIREMENT: '\(releaseRequirement)'", "-R=\"$DESIGNATED_REQUIREMENT\" .build/Moonglade.app", "-R=\"$DESIGNATED_REQUIREMENT\" \"$RUNNER_TEMP/extracted/Moonglade.app\"", "--draft", "--draft=false"] {
        try expect(source.contains(requirement), equals: true, "release requires \(requirement)")
    }
    try expect(source.contains("types: [published]"), equals: false, "publishing must follow the build")
    let validate = try source.range(of: "name: Check tag and version").unwrap(or: "missing early version check")
    let test = try source.range(of: "name: Test\n").unwrap(or: "missing tests")
    let upload = try source.range(of: "gh release upload").unwrap(or: "missing upload")
    let publish = try source.range(of: "gh release edit").unwrap(or: "missing publish")
    try expect(validate.lowerBound < test.lowerBound, equals: true, "validate before tests/signing")
    try expect(upload.lowerBound < publish.lowerBound, equals: true, "attach before publishing")
    try expect(source.contains("isDraft"), equals: true, "reruns must refuse published releases")
}

func testCIAndReleaseRunTheSameIntegrationAndResourceChecks() throws {
    for workflow in ["ci.yml", "release.yml"] {
        let source = try String(contentsOf: releaseRepository.appendingPathComponent(".github/workflows/\(workflow)"), encoding: .utf8)
        for check in ["actions/setup-node@", "node-version: '24.14.1'", "swift build", "swift run moonglade-tests", "node Tests/OpenCodePlugin/moonglade_test.mjs", "node --input-type=module --check < Sources/MoongladeCore/Resources/pi/moonglade.ts", "default.metallib.source-sha256", "plutil -lint config/Info.plist", "./scripts/build-app.sh", "./scripts/verify-bundle-resource.sh"] {
            try expect(source.contains(check), equals: true, "\(workflow) must run \(check)")
        }
    }
    let ci = try String(contentsOf: releaseRepository.appendingPathComponent(".github/workflows/ci.yml"), encoding: .utf8)
    try expect(ci.contains("needs.changes.outputs.shader == 'true'"), equals: true, "expensive shader build is path-filtered")
    try expect(ci.contains("Xcode_26.0.1"), equals: false, "no fixed Xcode minor")
    try expect(ci.contains("ls -d /Applications/Xcode_26*.app"), equals: true, "select Xcode by major version")
    let dependabot = try String(contentsOf: releaseRepository.appendingPathComponent(".github/dependabot.yml"), encoding: .utf8)
    try expect(dependabot.contains("github-actions"), equals: true, "maintain pinned actions")
    // The shader job is path-filtered to every file the drift check reads, so
    // it is the one CI copy; release.yml keeps its own because it gates a tag.
    let driftSteps = ci.components(separatedBy: "name: Detect shader drift").count - 1
    try expect(driftSteps, equals: 1, "one CI copy of the shader drift check")
    let drift = try ci.range(of: "name: Detect shader drift").unwrap(or: "missing shader drift check")
    let shaderJob = try ci.range(of: "\n  shader:\n").unwrap(or: "missing shader job")
    let testJob = try ci.range(of: "\n  test:\n").unwrap(or: "missing test job")
    try expect(shaderJob.upperBound < drift.lowerBound && drift.lowerBound < testJob.lowerBound, equals: true, "drift check lives in the shader job")
    try expect(ci.contains("echo \"  recorded: $recorded\" >&2"), equals: true, "drift failure shows the recorded hash")
}

func testPagesBuildsPullRequestsAndDeploysOnlyMain() throws {
    let source = try String(contentsOf: releaseRepository.appendingPathComponent(".github/workflows/pages.yml"), encoding: .utf8)
    for requirement in ["pull_request:", "Sources/MoongladeCore/Resources/icons/**", "cancel-in-progress: false", "needs: build", "github.ref == 'refs/heads/main'", "github.event_name != 'pull_request'", "persist-credentials: false"] {
        try expect(source.contains(requirement), equals: true, "Pages requires \(requirement)")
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
    try expect(output.contains("RUN: probe hang"), equals: true, "hung test announced before the watchdog fires")
    try expect(output.contains("HANG: probe hang"), equals: true, "watchdog names hung test")
}

func testTestProcessDeadlineTerminatesStubbornHelpers() throws {
    let fixture = try InstallerScriptFixture()
    let (status, output) = try fixture.run(URL(fileURLWithPath: CommandLine.arguments[0]), arguments: ["--runner-probe", "process-timeout"])
    try expect(status, equals: 0, "helper deadline probe: \(output)")
    try expect(output.contains("helper deadline enforced"), equals: true, "deadline throws after terminating stubborn helper")
}

private func releaseWorkflowStep(_ name: String) throws -> String {
    let source = try String(contentsOf: releaseRepository.appendingPathComponent(".github/workflows/release.yml"), encoding: .utf8)
    let start = try source.range(of: "      - name: \(name)\n").unwrap(or: "missing workflow step \(name)")
    let remaining = source[start.upperBound...]
    let end = remaining.range(of: "\n      -")?.lowerBound ?? remaining.endIndex
    let lines = remaining[..<end].components(separatedBy: "\n")
    let run = try lines.firstIndex(where: { $0.hasPrefix("        run:") }).unwrap(or: "step has no run command")
    if lines[run] == "        run: |" {
        return lines.dropFirst(run + 1).map { String($0.dropFirst(10)) }.joined(separator: "\n")
    }
    return String(lines[run].dropFirst("        run: ".count))
}

func testReleaseWorkflowRefusesPublishedAssetsAndResumesDrafts() throws {
    for state in ["missing", "true", "false"] {
        let fixture = try InstallerScriptFixture()
        try fixture.write("release-state", state)
        fixture.environment["TAG"] = "v0.5.0"
        fixture.environment["GITHUB_REPOSITORY"] = "fixture/Moonglade"
        let gh = try fixture.write("tools/gh", """
            #!/bin/sh
            set -eu
            case "$1 $2" in
                'release view')
                    state="$(cat "$FIXTURE/release-state")"
                    test "$state" != missing || exit 1
                    echo "$state" ;;
                'release create') echo true > "$FIXTURE/release-state" ;;
                'release upload')
                    test "$(cat "$FIXTURE/release-state")" = true
                    touch "$FIXTURE/uploaded" ;;
                'release edit')
                    test -f "$FIXTURE/uploaded"
                    echo false > "$FIXTURE/release-state" ;;
                *) exit 99 ;;
            esac
            """, executable: true)
        fixture.environment["PATH"] = gh.deletingLastPathComponent().path + ":/usr/bin:/bin"
        let prepare = try fixture.write("prepare.sh", "#!/bin/sh\n" + releaseWorkflowStep("Prepare draft release"), executable: true)
        let upload = try fixture.write("upload.sh", "#!/bin/sh\n" + releaseWorkflowStep("Attach the assets to the release"), executable: true)
        let publish = try fixture.write("publish.sh", "#!/bin/sh\n" + releaseWorkflowStep("Publish the complete release"), executable: true)
        let (prepareStatus, _) = try fixture.run(prepare)
        if state == "false" {
            try expect(prepareStatus != 0, equals: true, "published release cannot be rebuilt")
            let (uploadStatus, _) = try fixture.run(upload)
            try expect(uploadStatus != 0, equals: true, "published release cannot receive replacement assets")
            try expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("uploaded").path), equals: false, "no public assets changed")
        } else {
            try expect(prepareStatus, equals: 0, "create/resume draft")
            try expect(try fixture.read("release-state").trimmingCharacters(in: .whitespacesAndNewlines), equals: "true", "still draft before upload")
            try expect(try fixture.run(upload).0, equals: 0, "upload into draft")
            try expect(try fixture.run(publish).0, equals: 0, "publish only after upload")
        }
    }
}

func testReleaseWorkflowRejectsAMismatchedVersionBeforeBuilding() throws {
    let fixture = try InstallerScriptFixture()
    let plist: [String: String] = ["CFBundleShortVersionString": "0.5.0"]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try fixture.write("config/Info.plist", String(decoding: data, as: UTF8.self))
    let check = try fixture.write("check.sh", "#!/bin/sh\n" + releaseWorkflowStep("Check tag and version"), executable: true)
    fixture.environment["TAG"] = "v0.6.0"
    try expect(try fixture.run(check).0 != 0, equals: true, "wrong version fails before build/signing")
    fixture.environment["TAG"] = "v0.5.0"
    try expect(try fixture.run(check).0, equals: 0, "matching version passes")
}

func testAppInstallerAcceptsTheDoctorsRealForeignNotifyReport() throws {
    // install-app.sh recognises a deliberately preserved foreign notify by the
    // doctor's wording. Render the real check the way `moonglade doctor` prints
    // it, so a rewording fails here instead of failing every such install.
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let executable = try Bundle.main.executableURL.unwrap(or: "missing test executable")
    try Installer(homeDirectoryURL: home, executableURL: executable).install()
    try Data("notify = [\"/opt/othertool/bin/codex-notify.sh\"]\n".utf8).write(
        to: home.appendingPathComponent(".codex/config.toml")
    )
    let codex = try InstallationDoctor(homeDirectoryURL: home).diagnose()
        .first { $0.title == "Codex notify" }.unwrap(or: "missing Codex check")
    try expect(codex.passed, equals: false, "foreign notify is reported")

    let (fixture, script, bundle) = try appInstallerFixture()
    try fixture.write("doctor-report", "✗ \(codex.title): \(codex.detail)\n")
    fixture.environment["DOCTOR_RESULT"] = "recorded"
    let (status, output) = try fixture.run(script, arguments: [bundle.path])
    try expect(status, equals: 0, "real foreign notify report is advisory: \(output)")
    try expect(output.contains("Codex notify needs the manual forwarding step"), equals: true, "advisory is explained")
}

func testAppInstallerAcceptsTheDoctorsRealForeignStatusLineReport() throws {
    // The same contract for an Antigravity status line Moonglade left in
    // place: the doctor's own wording, advisory alone and fatal beside a
    // real failure.
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let settings = home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
    try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    try Data(#"{"statusLine":{"type":"command","command":"~/statusline.sh"}}"#.utf8).write(to: settings)
    let executable = try Bundle.main.executableURL.unwrap(or: "missing test executable")
    try Installer(homeDirectoryURL: home, executableURL: executable).install()
    let statusLine = try InstallationDoctor(homeDirectoryURL: home).diagnose()
        .first { $0.title == "Antigravity status line" }.unwrap(or: "missing Antigravity status line check")
    try expect(statusLine.passed, equals: false, "foreign status line is reported")

    let (fixture, script, bundle) = try appInstallerFixture()
    let report = "✗ \(statusLine.title): \(statusLine.detail)\n"
    try fixture.write("doctor-report", report)
    fixture.environment["DOCTOR_RESULT"] = "recorded"
    let (status, output) = try fixture.run(script, arguments: [bundle.path])
    try expect(status, equals: 0, "real foreign status line report is advisory: \(output)")
    try expect(output.contains("Antigravity needs the step shown above"), equals: true, "advisory is explained")

    try fixture.write("doctor-report", report + "✗ state directory: missing\n")
    let (brokenStatus, _) = try fixture.run(script, arguments: [bundle.path])
    try expect(brokenStatus != 0, equals: true, "a real failure beside it still fails the installation")
}

func testAppInstallerAcceptsAnAntigravityFileMoongladeCouldNotChange() throws {
    // Install wires everything else and exits 0, so an update that got this
    // far succeeded and must not be reported as failed.
    for path in [".gemini/config/hooks.json", ".gemini/antigravity-cli/settings.json"] {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let broken = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: broken.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Data("{\n  // mine\n}\n".utf8).write(to: broken)
        let executable = try Bundle.main.executableURL.unwrap(or: "missing test executable")
        try Installer(homeDirectoryURL: home, executableURL: executable).install()
        let report = InstallationDoctor(homeDirectoryURL: home).diagnose()
            .filter { !$0.passed }.map { "✗ \($0.title): \($0.detail)\n" }.joined()
        try expect(report.contains(path), equals: true, "\(path): the doctor names the file: \(report)")

        let (fixture, script, bundle) = try appInstallerFixture()
        try fixture.write("doctor-report", report)
        fixture.environment["DOCTOR_RESULT"] = "recorded"
        let (status, output) = try fixture.run(script, arguments: [bundle.path])
        try expect(status, equals: 0, "\(path): the installation succeeded: \(output)")
        try expect(output.contains("error:"), equals: false, "\(path): and is not called a failure: \(output)")
        try expect(output.contains("Antigravity needs the step shown above"), equals: true, "\(path): what is left is explained")
        try expect(output.contains("All good."), equals: false, "\(path): but not everything is wired")

        try fixture.write("doctor-report", report + "✗ hook binaries: missing or not executable: antigravity-hook.sh\n")
        let (missingStatus, _) = try fixture.run(script, arguments: [bundle.path])
        try expect(missingStatus != 0, equals: true, "\(path): a script install should have written is a failure")
    }
}

func testRunnerFlushesEachLineBeforeTheProcessDies() throws {
    let fixture = try InstallerScriptFixture()
    let (status, output) = try fixture.run(URL(fileURLWithPath: CommandLine.arguments[0]), arguments: ["--runner-probe", "killed"])
    try expect(status != 0, equals: true, "killed probe fails")
    try expect(output.contains("RUN: probe killed"), equals: true, "line-buffered RUN survives SIGKILL through redirected stdout: \(output)")
}

func testAppInstallerLaunchesThenExplainsHookAndDoctorFailures() throws {
    // A refused settings file or an unreadable state document must not leave
    // the freshly replaced app stopped: launch first, then say what failed and
    // the command that retries it, and only then exit non-zero.
    let cases: [(variable: String, value: String, failure: String, retry: String)] = [
        ("HOOK_STATUS", "1", "duplicate key \"hooks\"", "install"),
        ("DOCTOR_RESULT", "unreadable", "could not read state document", "doctor"),
    ]
    for testCase in cases {
        let (fixture, script, bundle) = try appInstallerFixture()
        fixture.environment[testCase.variable] = testCase.value
        let (status, output) = try fixture.run(script, arguments: [bundle.path])
        let cli = fixture.directory.appendingPathComponent("Applications/Moonglade.app/Contents/Resources/bin/moonglade").path
        try expect(status, equals: 1, "\(testCase.retry) failure fails the install: \(output)")
        try expect(try fixture.read("events"), equals: "copy\nlaunch\nhooks\ndoctor\n", "app launched before hooks and doctor ran")
        try expect(output.contains(testCase.failure), equals: true, "the failure itself is shown: \(output)")
        try expect(output.contains("The app is installed and running"), equals: true, "says the app is usable: \(output)")
        try expect(output.contains("\"\(cli)\" \(testCase.retry)"), equals: true, "names the retry command: \(output)")
        try expect(output.contains("All good."), equals: false, "a failed install is not reported healthy")
    }
}
