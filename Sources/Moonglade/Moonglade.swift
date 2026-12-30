import Foundation

import MoongladeCore

let arguments = Array(CommandLine.arguments.dropFirst())
let isHookInvocation = arguments.first == "hook"

/// The file this binary runs from. argv[0] is whatever the caller typed, and
/// `Bundle.main` reports the path the binary was started through — a symlink
/// on PATH stays a symlink — so the path is resolved before install copies it.
func currentExecutableURL() throws -> URL {
    guard let path = Bundle.main.executablePath,
          let url = BundledResources.resolvedExecutableURL(atPath: path) else {
        throw CocoaError(.fileNoSuchFile)
    }
    return url
}

do {
    let command = try CLICommand.parse(arguments: arguments)
    let environment = ProcessInfo.processInfo.environment
    // Always ~/.moonglade, the directory the app reads: an override honoured
    // here alone would send hook events where the app never looks.
    let homeDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
        ".moonglade",
        isDirectory: true
    )
    let repository = StateRepository(
        directoryURL: homeDirectory.appendingPathComponent("state", isDirectory: true)
    )

    let permissionSocket = PermissionSocketClient(
        socketURL: PermissionPromptService.socketURL(inMoongladeDirectory: homeDirectory)
    )

    switch command {
    case .help:
        print(CLICommand.usage)
    case .debug:
        print(DebugRenderer.render(sessions: try repository.loadSessions()))
    case let .install(selection):
        let report = try Installer(
            homeDirectoryURL: FileManager.default.homeDirectoryForCurrentUser,
            executableURL: try currentExecutableURL()
        ).run(selection)
        report.lines.forEach { print($0) }
        if report.hasFailures {
            exit(1)
        }
    case .uninstall:
        let notices = try Installer(
            homeDirectoryURL: FileManager.default.homeDirectoryForCurrentUser,
            executableURL: try currentExecutableURL()
        ).uninstall()
        print(notices.isEmpty ? "Moonglade files removed." : "Moonglade files removed, except:")
        for notice in notices {
            print("- \(notice)")
        }
    case .doctor:
        let checks = InstallationDoctor(
            homeDirectoryURL: FileManager.default.homeDirectoryForCurrentUser
        ).diagnose()
        for check in checks {
            let mark = switch check.outcome {
            case .passed: "✓"
            case .failed: "✗"
            case .notConnected: "–"
            }
            print("\(mark) \(check.title): \(check.detail)")
        }
        if checks.contains(where: { $0.outcome == .failed }) {
            exit(1)
        }
    case let .claudeHook(event, processID):
        let payload = try BoundedInput.readHookPayload(from: .standardInput)
        // After the state is written, and also when it could not be: a prompt
        // that was answered must leave the panel either way.
        defer { permissionSocket.reportClaudeEvent(event, payload: payload, agentProcessID: processID) }
        try ClaudeHookProcessor(repository: repository).process(
            event: event,
            payload: payload,
            environment: environment,
            processID: processID
        )
    case let .claudePermission(processID):
        // Printing nothing leaves the decision to Claude's own prompt, so
        // every failure ends here, in silence.
        guard let payload = try? BoundedInput.read(from: .standardInput) else {
            BoundedInput.discardRest(of: .standardInput)
            break
        }
        guard let response = permissionSocket.claudeResponse(to: payload, agentProcessID: processID) else { break }
        FileHandle.standardOutput.write(response)
    case let .codexNotify(processID):
        try CodexNotifyProcessor(repository: repository).process(
            payload: try BoundedInput.readHookPayload(from: .standardInput),
            processID: processID,
            environment: environment
        )
    case let .antigravityHook(event, processID):
        try AntigravityEventProcessor(repository: repository).processHook(
            event: event,
            payload: try BoundedInput.readHookPayload(from: .standardInput),
            environment: environment,
            processID: processID
        )
    case let .antigravityStatusLine(processID):
        try AntigravityEventProcessor(repository: repository).processStatusLine(
            payload: try BoundedInput.readHookPayload(from: .standardInput),
            environment: environment,
            processID: processID
        )
    case .claudeLimits:
        ClaudeUsageLimits(moongladeDirectoryURL: homeDirectory).record(statusLineFrom: .standardInput)
    }
} catch InputError.payloadTooLarge where isHookInvocation {
    // A fixed message like the one below: the payload itself never reaches the log.
    NSLog("MOONGLADE_HOOK_FAILURE: hook payload exceeded %ld bytes", BoundedInput.maximumHookPayloadSize)
} catch {
    if !isHookInvocation {
        FileHandle.standardError.write(Data("moonglade: \(error)\n".utf8))
        exit(1)
    }
    NSLog("MOONGLADE_HOOK_FAILURE: local hook processing failed")
}
