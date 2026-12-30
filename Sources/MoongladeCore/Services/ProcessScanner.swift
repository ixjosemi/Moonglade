import CoreServices
import Darwin
import Foundation

public struct DetectedAgentProcess: Equatable, Sendable {
    public let tool: AgentTool
    public let processID: Int32
    public let processIdentity: ProcessIdentity?
    public let cwd: String
    public let terminal: TerminalContext
    public let elapsedSeconds: TimeInterval

    public init(
        tool: AgentTool,
        processID: Int32,
        processIdentity: ProcessIdentity? = nil,
        cwd: String,
        terminal: TerminalContext,
        elapsedSeconds: TimeInterval = .greatestFiniteMagnitude
    ) {
        self.tool = tool
        self.processID = processID
        self.processIdentity = processIdentity
        self.cwd = cwd
        self.terminal = terminal
        self.elapsedSeconds = elapsedSeconds
    }
}

public protocol ProcessScanning: Sendable {
    func activeProcesses() throws -> [DetectedAgentProcess]
    func basicActiveProcesses() throws -> [DetectedAgentProcess]
    /// `sessionTitles` maps a process ID to the name its agent reported for
    /// the session, which is the strongest signal for telling apart several
    /// panes sharing one directory. `herdrCoreBindings` maps a process ID to
    /// the herdr-core terminal its integration reported; libproc cannot see
    /// it, because it exists only in the agent's environment.
    func enrichTerminalContexts(
        in processes: [DetectedAgentProcess],
        sessionTitles: [Int32: String],
        herdrCoreBindings: [Int32: HerdrCoreTerminalBinding]
    ) -> [DetectedAgentProcess]
}

public extension ProcessScanning {
    func basicActiveProcesses() throws -> [DetectedAgentProcess] { try activeProcesses() }
    func enrichTerminalContexts(
        in processes: [DetectedAgentProcess],
        sessionTitles: [Int32: String] = [:],
        herdrCoreBindings: [Int32: HerdrCoreTerminalBinding] = [:]
    ) -> [DetectedAgentProcess] { processes }
}

public struct SystemProcessScanner: ProcessScanning {
    /// Returns the currently visible Ghostty terminals, or nil when Ghostty
    /// cannot be queried. Injectable so behavioral tests stay deterministic.
    public typealias GhosttyTerminalSource = @Sendable () -> [GhosttyTerminal]?
    /// Answers for one herdr-core terminal, or says why it could not: the
    /// core unreachable, or answering without the terminal.
    public typealias HerdrCoreTerminalSource = HerdrCoreTerminalQueryCache.Query

    private let terminalQueryCache: GhosttyTerminalQueryCache
    private let herdrCoreQueryCache: HerdrCoreTerminalQueryCache
    private let assignmentMemory = GhosttyAssignmentMemory()
    private let commandCache = ProcessCommandCache()

    public init() {
        // The 10 s failure cooldown skips at least one 5 s active heartbeat after a
        // timeout while allowing a prompt retry; topology changes still refresh.
        self.init(
            terminalQueryCache: GhosttyTerminalQueryCache(
                timeToLive: 30,
                failureTimeToLive: 10,
                isAutomationGranted: { SystemProcessScanner.isGhosttyAutomationGranted() }
            ) {
                try? SystemProcessScanner.queryGhosttyTerminals()
            },
            herdrCoreQueryCache: HerdrCoreTerminalQueryCache(
                timeToLive: 30,
                failureTimeToLive: 10
            ) {
                binding in
                do throws(HerdrCoreQueryError) {
                    return .success(try SystemProcessScanner.queryHerdrCoreTerminal(binding))
                } catch {
                    return .failure(error)
                }
            }
        )
    }

    /// Zero TTLs preserve the injected sources' call-per-scan semantics.
    public init(
        ghosttyTerminalSource: @escaping GhosttyTerminalSource,
        isGhosttyAutomationGranted: @escaping @Sendable () -> Bool = { true },
        herdrCoreTerminalSource: @escaping HerdrCoreTerminalSource = { _ in .failure(.socketUnavailable) }
    ) {
        self.init(
            terminalQueryCache: GhosttyTerminalQueryCache(
                timeToLive: 0,
                failureTimeToLive: 0,
                isAutomationGranted: isGhosttyAutomationGranted,
                query: ghosttyTerminalSource
            ),
            herdrCoreQueryCache: HerdrCoreTerminalQueryCache(
                timeToLive: 0,
                failureTimeToLive: 0,
                query: herdrCoreTerminalSource
            )
        )
    }

    private init(
        terminalQueryCache: GhosttyTerminalQueryCache,
        herdrCoreQueryCache: HerdrCoreTerminalQueryCache
    ) {
        self.terminalQueryCache = terminalQueryCache
        self.herdrCoreQueryCache = herdrCoreQueryCache
    }

    public func activeProcesses() throws -> [DetectedAgentProcess] {
        enrichTerminalContexts(in: try basicActiveProcesses())
    }

    public func basicActiveProcesses() throws -> [DetectedAgentProcess] {
        let scanToken = commandCache.beginScan()
        let processIDs: [pid_t]
        do {
            processIDs = try Self.allProcessIDs()
        } catch {
            // Without the process table this scan saw nothing, so it has no
            // eviction evidence to offer — release its bookkeeping and leave
            // the previous scan's entries alone.
            commandCache.discardScan(scanToken)
            throw error
        }
        let classified = processIDs.compactMap { processID in
            detectAgentProcess(processID, scanToken: scanToken)
        }
        // A scan asks the command cache about every visible process and every
        // terminal ancestor it walks, so sweeping here evicts exactly the ones
        // that have since exited.
        commandCache.sweep(scanToken: scanToken)
        return Self.droppingRuntimeLaunchers(classified)
    }

    public func enrichTerminalContexts(
        in processes: [DetectedAgentProcess],
        sessionTitles: [Int32: String] = [:],
        herdrCoreBindings: [Int32: HerdrCoreTerminalBinding] = [:]
    ) -> [DetectedAgentProcess] {
        // A pane herdr-core keeps — every Mirador pane — is not a Ghostty
        // surface, whatever TERM_PROGRAM it inherited, so it never enters the
        // Ghostty matcher, where it could only claim someone else's tab.
        let herdrCoreHosted = processes.filter { herdrCoreBindings[$0.processID] != nil }
        let detected = processes.filter { herdrCoreBindings[$0.processID] == nil }
        return titledByHerdrCore(herdrCoreHosted, bindings: herdrCoreBindings)
            + enrichGhosttyContexts(in: detected, sessionTitles: sessionTitles)
    }

    /// herdr-core's `title` is the name the agent gave its pane. It names
    /// the row only when this process runs in the pane's foreground job: a
    /// binding inherited from another pane (a daemon started elsewhere) is not
    /// evidence about this one.
    private func titledByHerdrCore(
        _ processes: [DetectedAgentProcess],
        bindings: [Int32: HerdrCoreTerminalBinding]
    ) -> [DetectedAgentProcess] {
        guard !processes.isEmpty else { return [] }
        let terminals = herdrCoreQueryCache.terminals(
            for: Set(processes.compactMap { bindings[$0.processID] })
        )
        return processes.map { process in
            guard let binding = bindings[process.processID],
                  let terminal = terminals[binding],
                  let title = terminal.title,
                  let foreground = terminal.foregroundProcessID,
                  Self.runsInForegroundJob(process.processID, foreground: foreground) else {
                return process
            }
            return DetectedAgentProcess(
                tool: process.tool,
                processID: process.processID,
                processIdentity: process.processIdentity,
                cwd: process.cwd,
                terminal: TerminalContext(
                    termProgram: process.terminal.termProgram,
                    tty: process.terminal.tty,
                    windowTitleHint: title
                ),
                elapsedSeconds: process.elapsedSeconds
            )
        }
    }

    /// herdr-core reports the pane's foreground process. The agent is what
    /// the pane shows when it is that process, or descends from it inside the
    /// same process group — an agent a foreground launcher such as npx
    /// started. Descent alone is not enough: the foreground process is often
    /// the pane's interactive shell, and a job-control shell gives every job
    /// it starts its own process group, so `opencode serve &` is its
    /// descendant but no part of what the pane shows.
    private static func runsInForegroundJob(_ processID: pid_t, foreground: pid_t) -> Bool {
        guard processID != foreground else { return true }
        guard processLineage(of: processID).contains(foreground),
              let group = bsdInfo(processID: processID)?.pbi_pgid,
              let foregroundGroup = bsdInfo(processID: foreground)?.pbi_pgid else {
            return false
        }
        return group == foregroundGroup
    }

    /// A process and its ancestors up to launchd, bounded like the host walk.
    package static func processLineage(of processID: pid_t) -> [pid_t] {
        var lineage = [processID]
        var ancestorProcessID = parentProcessID(of: processID)
        for _ in 0..<8 {
            guard let current = ancestorProcessID, current > 1 else { break }
            lineage.append(current)
            ancestorProcessID = parentProcessID(of: current)
        }
        return lineage
    }

    private func enrichGhosttyContexts(
        in detected: [DetectedAgentProcess],
        sessionTitles: [Int32: String]
    ) -> [DetectedAgentProcess] {
        let ghosttyProcesses = detected.filter { $0.terminal.termProgram == "ghostty" }
        guard !ghosttyProcesses.isEmpty,
               let terminals = terminalQueryCache.terminals(
                   hostingProcessIDs: Set(ghosttyProcesses.map(\.processID)),
                   processGenerationKeys: Set(ghosttyProcesses.map(GhosttySessionMatcher.assignmentKey))
               ) else {
            return detected
        }
        let nonGhosttyProcesses = detected.filter { $0.terminal.termProgram != "ghostty" }
        let match = GhosttySessionMatcher.match(
            processes: ghosttyProcesses,
            terminals: terminals,
            sessionTitles: sessionTitles,
            previousAssignments: assignmentMemory.assignments()
        )
        assignmentMemory.remember(match.identifiedTerminalIDs)
        let matched = match.processes
        let matchedByKey = Dictionary(
            matched.map { (GhosttySessionMatcher.assignmentKey(for: $0), $0) },
            uniquingKeysWith: { $1 }
        )
        let unresolvedGhosttyProcesses = ghosttyProcesses.filter {
            matchedByKey[GhosttySessionMatcher.assignmentKey(for: $0)] == nil
        }.map(GhosttySessionMatcher.unplaced)
        return nonGhosttyProcesses + matched + unresolvedGhosttyProcesses
    }

    /// Lists every process ID visible to this user via libproc, without
    /// spawning helper processes. Retries with headroom because the process
    /// table can grow between the sizing call and the fetch.
    private static func allProcessIDs() throws -> [pid_t] {
        for _ in 0..<3 {
            let sizeInBytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
            guard sizeInBytes > 0 else { throw POSIXError(.EIO) }
            let capacity = Int(sizeInBytes) / MemoryLayout<pid_t>.stride + 64
            var buffer = [pid_t](repeating: 0, count: capacity)
            let filledBytes = buffer.withUnsafeMutableBytes { raw in
                proc_listpids(UInt32(PROC_ALL_PIDS), 0, raw.baseAddress, Int32(raw.count))
            }
            guard filledBytes > 0 else { throw POSIXError(.EIO) }
            let filledCount = Int(filledBytes) / MemoryLayout<pid_t>.stride
            guard filledCount < capacity else { continue }
            return buffer.prefix(filledCount).filter { $0 > 0 }
        }
        throw POSIXError(.EAGAIN)
    }

    private struct ClassifiedAgentProcess {
        let process: DetectedAgentProcess
        let viaRuntimeLauncher: Bool
    }

    /// Classifies one process, returning nil unless it is a running agent
    /// whose metadata is fully readable. Processes that exit mid-scan simply
    /// disappear from the result instead of failing the whole scan.
    private func detectAgentProcess(_ processID: pid_t, scanToken: UUID) -> ClassifiedAgentProcess? {
        guard let initialInfo = Self.bsdInfo(processID: processID),
              initialInfo.pbi_status != UInt32(SZOMB) else {
            return nil
        }
        let initialIdentity = Self.processIdentity(from: initialInfo, processID: processID)
        let initialExecutableName = Self.executableName(of: initialInfo)
        let command = command(
            ofProcess: processID,
            identity: initialIdentity,
            executableName: initialExecutableName,
            scanToken: scanToken
        )
        guard let classification = Self.agentTool(of: command),
              !Self.isCodexDaemon(command, info: initialInfo, commandOf: {
                  self.command(ofProcess: $0, scanToken: scanToken)
              }),
              let cwd = Self.workingDirectory(processID: processID),
              let bsdInfo = Self.bsdInfo(processID: processID),
              bsdInfo.pbi_status != UInt32(SZOMB),
              initialIdentity == Self.processIdentity(from: bsdInfo, processID: processID),
              initialExecutableName == Self.executableName(of: bsdInfo) else {
            return nil
        }
        let identity = Self.processIdentity(from: bsdInfo, processID: processID)
        let startedAt = TimeInterval(identity.kernelStartTimeMicroseconds) / 1_000_000
        return ClassifiedAgentProcess(
            process: DetectedAgentProcess(
                tool: classification.tool,
                processID: processID,
                processIdentity: identity,
                cwd: cwd,
                terminal: TerminalContext(
                    termProgram: hostTerminalProgram(descendant: bsdInfo, scanToken: scanToken),
                    tty: Self.controllingTTY(bsdInfo)
                ),
                elapsedSeconds: max(0, Date().timeIntervalSince1970 - startedAt)
            ),
            viaRuntimeLauncher: classification.viaRuntimeLauncher
        )
    }

    /// Codex's daemon outlives every window and owns none, so like
    /// `opencode serve` it is never a session, and the reaper rebinds the
    /// documents that record it. An app-server an app runs is where that
    /// app's conversations live, and stays one.
    private static func isCodexDaemon(
        _ command: ProcessCommand,
        info: proc_bsdinfo,
        commandOf: (pid_t) -> ProcessCommand
    ) -> Bool {
        isCodexAppServer(command)
            && controllingTTY(info) == nil
            && !isRunByApp(pid_t(info.pbi_pid), commandOf: commandOf)
    }

    /// The scan's rules for one process: whether it serves every window of its
    /// tool, so that no single session may end it.
    package static func isSharedService(_ processID: pid_t) -> Bool {
        let command = readCommand(ofProcess: processID)
        if let classification = classifiedTool(of: command),
           isBackgroundService(classification, command: command) { return true }
        guard let info = bsdInfo(processID: processID) else { return false }
        return isCodexDaemon(command, info: info, commandOf: readCommand(ofProcess:))
    }

    /// Whether an app, rather than a Codex window, started a process: the
    /// first ancestor that is either decides. The window that starts the
    /// daemon stays its parent until it closes, and the terminal app above
    /// that window hosts the window, not the daemon. An npm launcher is
    /// neither: it only passes on what started it.
    private static func isRunByApp(_ processID: pid_t, commandOf: (pid_t) -> ProcessCommand) -> Bool {
        for ancestor in processLineage(of: processID).dropFirst() {
            let command = commandOf(ancestor)
            if let agent = classifiedTool(of: command), agent.tool == .codex, !agent.viaRuntimeLauncher {
                return false
            }
            if classify(command, { $0.contains(".app/Contents/") ? true : nil }) == true { return true }
        }
        return false
    }

    /// npm-style CLIs often pair a runtime launcher (`node .../bin/codex`)
    /// with the platform binary it spawns; both processes carry the tool
    /// name, but only the leaf is the agent. Launcher ancestors of a
    /// detected same-tool process are dropped. Native ancestors are kept:
    /// an agent started from inside another agent's shell is a real session.
    private static func droppingRuntimeLaunchers(
        _ classified: [ClassifiedAgentProcess]
    ) -> [DetectedAgentProcess] {
        let launcherProcessIDsByTool: [AgentTool: Set<pid_t>] = classified
            .filter(\.viaRuntimeLauncher)
            .reduce(into: [:]) { result, entry in
                result[entry.process.tool, default: []].insert(entry.process.processID)
            }
        guard !launcherProcessIDsByTool.isEmpty else { return classified.map(\.process) }
        var droppedProcessIDs: Set<pid_t> = []
        for entry in classified {
            guard let launcherProcessIDs = launcherProcessIDsByTool[entry.process.tool] else {
                continue
            }
            var ancestorProcessID = parentProcessID(of: entry.process.processID)
            for _ in 0..<8 {
                guard let current = ancestorProcessID, current > 1 else { break }
                if launcherProcessIDs.contains(current) {
                    droppedProcessIDs.insert(current)
                }
                ancestorProcessID = parentProcessID(of: current)
            }
        }
        return classified.map(\.process).filter {
            !droppedProcessIDs.contains($0.processID)
        }
    }

    /// The apps the scan itself has to recognize. They decide nothing about
    /// focusing, which finds any app; an app is listed only when a row or a
    /// match depends on it:
    /// - Ghostty: only its processes enter the matcher that finds their panes.
    /// - Orca: its panes share a daemon and a directory, so the reaper must
    ///   not rebind a session to one of them by directory.
    /// - Claude for Desktop: its sessions have no TTY, so this is what gives
    ///   one a row before any hook reports it. The binary's path is matched
    ///   with its case, because the `claude.app` helper it runs Claude Code
    ///   from is not the app.
    private static let terminalAppMarkers: [(pathMarker: String, termProgram: String)] = [
        ("/Ghostty.app/", "ghostty"),
        ("/Orca.app/Contents/MacOS/", "Orca"),
        ("/Claude.app/Contents/MacOS/", "Claude_Desktop"),
    ]

    /// Walks up the parent chain looking for one of the apps above.
    /// Both the kernel-resolved executable path and argv[0] are checked, for
    /// the same reason as agent matching: either side may hide behind a
    /// symlink. The walk is bounded and stops at launchd.
    private func hostTerminalProgram(descendant: proc_bsdinfo, scanToken: UUID) -> String? {
        var ancestorProcessID = pid_t(descendant.pbi_ppid)
        for _ in 0..<8 {
            guard ancestorProcessID > 1 else { return nil }
            if let program = terminalProgram(ofProcess: ancestorProcessID, scanToken: scanToken) {
                return program
            }
            guard let parent = Self.parentProcessID(of: ancestorProcessID) else { return nil }
            ancestorProcessID = parent
        }
        return nil
    }

    /// Parent resolution that survives root-owned intermediaries: Ghostty and
    /// Terminal spawn shells through /usr/bin/login (root), where
    /// proc_pidinfo returns EPERM for unprivileged callers and would abort
    /// the ancestor walk one hop before the terminal app. The kinfo_proc
    /// sysctl — the same interface ps uses — remains readable there.
    public static func parentProcessID(of processID: pid_t) -> pid_t? {
        if let info = bsdInfo(processID: processID) {
            return pid_t(info.pbi_ppid)
        }
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, processID]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0,
              size >= MemoryLayout<kinfo_proc>.size,
              info.kp_proc.p_pid == processID else {
            return nil
        }
        return info.kp_eproc.e_ppid
    }

    /// The process, or its nearest ancestor, that runs the tool. An
    /// integration's script reports its parent, which is the agent unless
    /// something of the user's stands between them. Nil when that ancestor is
    /// the tool's background service: whichever window started the service is
    /// its parent, and says nothing about the session being reported.
    public static func nearestProcess(running tool: AgentTool, from processID: pid_t) -> pid_t? {
        for ancestor in processLineage(of: processID) {
            let command = readCommand(ofProcess: ancestor)
            guard classifiedTool(of: command)?.tool == tool else { continue }
            return agentTool(of: command) == nil ? nil : ancestor
        }
        return nil
    }

    private func terminalProgram(ofProcess processID: pid_t, scanToken: UUID) -> String? {
        Self.classify(command(ofProcess: processID, scanToken: scanToken)) { identifier in
            Self.terminalAppMarkers.first { identifier.contains($0.pathMarker) }?.termProgram
        }
    }

    /// A process is an agent when the basename of its kernel-resolved
    /// executable path or of its argv[0] names a supported tool. The argv[0]
    /// fallback covers versioned installs behind symlinks, such as
    /// ~/.local/bin/claude -> .../claude/versions/2.1.214. Script-runtime
    /// CLIs (Pi installs via npm) name only the runtime in both places, so
    /// when the command is a known runtime the script path in the leading
    /// arguments is classified instead.
    public static func agentTool(
        of command: ProcessCommand
    ) -> (tool: AgentTool, viaRuntimeLauncher: Bool)? {
        guard let classification = classifiedTool(of: command),
              !isBackgroundService(classification, command: command) else {
            return nil
        }
        return classification
    }

    private static func classifiedTool(
        of command: ProcessCommand
    ) -> (tool: AgentTool, viaRuntimeLauncher: Bool)? {
        if let tool = classify(command, classifyToolName) {
            return (tool, false)
        }
        guard classify(command, isScriptRuntime) == true else {
            return nil
        }
        return command.leadingArguments
            .dropFirst()
            .first { !$0.hasPrefix("-") }
            .flatMap(classifyToolName)
            .map { ($0, true) }
    }

    private static let scriptRuntimeNames: Set<String> = ["node", "bun", "deno"]

    /// OpenCode 2 hosts every session in one background service,
    /// `opencode serve` (`--service` when a TUI started it). It owns no
    /// terminal and outlives every window, so it is never a session: plugin
    /// documents record its PID, and the reaper rebinds them to the TUI the
    /// user sees only while the service itself is not mistaken for one.
    /// Antigravity's shared server, `agy server`, is the same arrangement.
    /// Only the subcommand position names it — the first operand after the
    /// tool, past a runtime launcher's script — so a window started as
    /// `opencode run serve` is still a window.
    private static func isBackgroundService(
        _ classification: (tool: AgentTool, viaRuntimeLauncher: Bool),
        command: ProcessCommand
    ) -> Bool {
        guard let subcommand = backgroundServiceSubcommands[classification.tool] else { return false }
        let operands = command.leadingArguments.dropFirst().filter { !$0.hasPrefix("-") }
        return operands.dropFirst(classification.viaRuntimeLauncher ? 1 : 0).first == subcommand
    }

    private static let backgroundServiceSubcommands: [AgentTool: String] = [
        .antigravity: "server",
        .opencode: "serve",
    ]

    /// Codex keeps its conversations in `codex app-server`: a daemon every
    /// window shares, or a child of the app or editor extension that shows
    /// them. Options may come first, each with a value of its own
    /// (`codex -c features.x=true app-server`), so the subcommand is the
    /// first operand that does not follow an option.
    package static func isCodexAppServer(_ command: ProcessCommand) -> Bool {
        guard let classification = classifiedTool(of: command), classification.tool == .codex else { return false }
        var arguments = command.leadingArguments.dropFirst()
        if classification.viaRuntimeLauncher {
            arguments = arguments.drop { $0.hasPrefix("-") }.dropFirst()
        }
        let precedingArguments = arguments.prefix { $0 != "app-server" }
        guard precedingArguments.count < arguments.count else { return false }
        return zip(precedingArguments, [""] + precedingArguments).allSatisfy { argument, previous in
            argument.hasPrefix("-") || previous.hasPrefix("-")
        }
    }

    /// A tool is named by its raw value, and Antigravity also by the `agy`
    /// its CLI installs as: Homebrew's wrapper runs the same CLI from a
    /// binary called `antigravity`.
    private static func classifyToolName(_ identifier: String) -> AgentTool? {
        let name = lastPathComponent(of: identifier)
        return name == AgentTool.antigravity.commandName ? .antigravity : AgentTool(rawValue: name)
    }

    private static func isScriptRuntime(_ identifier: String) -> Bool? {
        scriptRuntimeNames.contains(lastPathComponent(of: identifier)) ? true : nil
    }

    /// The basename of a path, scanned over UTF-8 bytes.
    ///
    /// `URL(fileURLWithPath:)` answers the same question by lstat'ing the
    /// path, RFC3986-parsing it, allocating an object, and resolving an empty
    /// path against the current working directory — work the heartbeat cannot
    /// afford for every candidate string of every process on the machine, and
    /// which made an unreadable command line classify against Moonglade's own
    /// directory. Iterating `Character`s instead is also too slow here: every
    /// step costs a grapheme-break lookup, and this scans the whole process
    /// table. `/` is a single byte that never appears inside a multi-byte
    /// UTF-8 sequence, so a byte scan splits any path correctly.
    private static func lastPathComponent(of path: String) -> String {
        let separator = UInt8(ascii: "/")
        let bytes = path.utf8
        var end = bytes.endIndex
        while end > bytes.startIndex, bytes[bytes.index(before: end)] == separator {
            end = bytes.index(before: end)
        }
        guard end > bytes.startIndex else { return path.isEmpty ? "" : "/" }
        var start = end
        while start > bytes.startIndex, bytes[bytes.index(before: start)] != separator {
            start = bytes.index(before: start)
        }
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    /// Applies a classifier to the kernel-resolved executable path first and
    /// argv[0] second. Either side may hide behind a symlink, so both must be
    /// considered.
    private static func classify<Classification>(
        _ command: ProcessCommand,
        _ classify: (String) -> Classification?
    ) -> Classification? {
        if let path = command.executablePath, let match = classify(path) {
            return match
        }
        guard let argumentZero = command.leadingArguments.first, !argumentZero.isEmpty else {
            return nil
        }
        return classify(argumentZero)
    }

    /// The command line behind a pid, read once per process image.
    /// Identity is what makes the answer cacheable, so a process whose
    /// identity is unreadable — root-owned intermediaries such as
    /// /usr/bin/login deny proc_pidinfo — is read directly rather than filed
    /// under a key that cannot tell its generations apart.
    private func command(ofProcess processID: pid_t, scanToken: UUID) -> ProcessCommand {
        guard let info = Self.bsdInfo(processID: processID), info.pbi_status != UInt32(SZOMB) else {
            return Self.readCommand(ofProcess: processID)
        }
        return command(
            ofProcess: processID,
            identity: Self.processIdentity(from: info, processID: processID),
            executableName: Self.executableName(of: info),
            scanToken: scanToken
        )
    }

    private func command(
        ofProcess processID: pid_t,
        identity: ProcessIdentity,
        executableName: String,
        scanToken: UUID
    ) -> ProcessCommand {
        commandCache.command(
            for: identity,
            executableName: executableName,
            scanToken: scanToken
        ) { Self.readCommand(ofProcess: processID) }
    }

    /// The name the kernel gives the process at every `exec`: `pbi_name`,
    /// or the shorter `pbi_comm` when that is empty. It comes with the
    /// `proc_bsdinfo` every scan already reads, and is what tells the command
    /// cache that a process replaced its image.
    private static func executableName(of info: proc_bsdinfo) -> String {
        let name = cString(info.pbi_name)
        return name.isEmpty ? cString(info.pbi_comm) : name
    }

    private static func cString<Storage>(_ storage: Storage) -> String {
        withUnsafeBytes(of: storage) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    /// Four arguments are enough for every classifier: argv[0] names the
    /// command, and a runtime launcher's script path follows within a couple
    /// of flags. Each is cut at the path limit, because only basenames and
    /// subcommands are ever classified and a prompt passed on the command
    /// line would otherwise be cached for the life of the process.
    package static func readCommand(ofProcess processID: pid_t) -> ProcessCommand {
        ProcessCommand(
            executablePath: executablePath(processID: processID),
            leadingArguments: firstArguments(
                processID: processID,
                count: 4,
                maximumBytes: Int(MAXPATHLEN)
            )
        )
    }

    /// Every argument, for telling which flags a process runs with. Each is
    /// cut to a flag's length, which keeps a prompt passed among them out.
    package static func arguments(of processID: pid_t) -> [String] {
        firstArguments(processID: processID, count: .max, maximumBytes: 64)
    }

    package static func executablePath(processID: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(processID, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func workingDirectory(processID: pid_t) -> String? {
        var vnodeInfo = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(processID, PROC_PIDVNODEPATHINFO, 0, &vnodeInfo, size) == size else {
            return nil
        }
        return cString(vnodeInfo.pvi_cdir.vip_path)
    }

    /// The /dev path of a process's controlling terminal, or nil when it has
    /// none or cannot be read.
    public static func controllingTTY(of processID: pid_t) -> String? {
        bsdInfo(processID: processID).flatMap(controllingTTY)
    }

    /// Whether a process prints to its controlling terminal, rather than to a
    /// pipe or a file while it merely runs from one.
    package static func printsToControllingTerminal(_ processID: pid_t) -> Bool {
        guard let terminal = bsdInfo(processID: processID)?.e_tdev, terminal != UInt32.max else { return false }
        var output = vnode_fdinfo()
        let size = Int32(MemoryLayout<vnode_fdinfo>.size)
        return proc_pidfdinfo(processID, STDOUT_FILENO, PROC_PIDFDVNODEINFO, &output, size) == size
            && output.pvi.vi_type == VCHR.rawValue
            && output.pvi.vi_stat.vst_rdev == terminal
    }

    /// Maps the controlling terminal device to its /dev path. NODEV
    /// (all bits set) means the process has no controlling terminal.
    private static func controllingTTY(_ info: proc_bsdinfo) -> String? {
        guard info.e_tdev != UInt32.max,
              let deviceName = devname(dev_t(bitPattern: info.e_tdev), mode_t(S_IFCHR)) else {
            return nil
        }
        return "/dev/" + String(cString: deviceName)
    }

    private static func bsdInfo(processID: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(processID, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return nil
        }
        return info
    }

    public static func processIdentity(of processID: pid_t) -> ProcessIdentity? {
        guard let info = bsdInfo(processID: processID), info.pbi_status != UInt32(SZOMB) else {
            return nil
        }
        return processIdentity(from: info, processID: processID)
    }

    private static func processIdentity(from info: proc_bsdinfo, processID: pid_t) -> ProcessIdentity {
        ProcessIdentity(
            processID: processID,
            kernelStartTimeMicroseconds: UInt64(info.pbi_start_tvsec) * 1_000_000
                + UInt64(info.pbi_start_tvusec)
        )
    }

    /// Reads the leading argv strings through KERN_PROCARGS2. The buffer
    /// layout is: argc, then the executable path, NUL padding, then the argv
    /// strings separated by NULs. Only readable for the current user's
    /// processes; anything else yields an empty array.
    private static func firstArguments(processID: pid_t, count: Int, maximumBytes: Int) -> [String] {
        var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, processID]
        var size = 0
        guard sysctl(&name, UInt32(name.count), nil, &size, nil, 0) == 0, size > 0 else {
            return []
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, UInt32(name.count), &buffer, &size, nil, 0) == 0 else { return [] }
        let argumentCountWidth = MemoryLayout<Int32>.size
        guard size > argumentCountWidth else { return [] }
        let argumentCount = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        let content = buffer[argumentCountWidth..<size]
        guard let executablePathEnd = content.firstIndex(of: 0) else { return [] }
        var cursor = content[executablePathEnd...].prefix(while: { $0 == 0 }).endIndex
        var arguments: [String] = []
        while arguments.count < min(count, Int(argumentCount)), cursor < content.endIndex {
            let argumentBytes = content[cursor...].prefix(while: { $0 != 0 })
            arguments.append(String(decoding: argumentBytes.prefix(maximumBytes), as: UTF8.self))
            cursor = argumentBytes.endIndex + 1
        }
        return arguments
    }

    /// Whether macOS already lets Moonglade automate Ghostty. This never
    /// prompts and sends Ghostty nothing: the permission dialog belongs to
    /// the user's first jump, not to a scan nobody asked for.
    private static func isGhosttyAutomationGranted() -> Bool {
        AEDeterminePermissionToAutomateTarget(
            NSAppleEventDescriptor(bundleIdentifier: "com.mitchellh.ghostty").aeDesc,
            AEEventClass(typeWildCard),
            AEEventID(typeWildCard),
            false
        ) == noErr
    }

    package static let ghosttyTerminalsScript = """
        const app = Application("com.mitchellh.ghostty");
        if (!app.running()) throw new Error("Ghostty is not running");
        function optionalProperty(terminal, name) {
          try {
            if (typeof terminal[name] !== "function") return null;
            return terminal[name]();
          } catch (_) {
            return null;
          }
        }
        JSON.stringify(app.terminals().map(t => ({
          id: t.id(), name: t.name(), cwd: t.workingDirectory(),
          pid: optionalProperty(t, "pid"), tty: optionalProperty(t, "tty")
        })))
        """

    static func queryGhosttyTerminals() throws -> [GhosttyTerminal] {
        let result = try Self.run(
            "/usr/bin/osascript",
            arguments: ["-l", "JavaScript", "-e", ghosttyTerminalsScript],
            timeout: 2
        )
        guard result.status == 0 else { throw POSIXError(.EIO) }
        return try JSONDecoder().decode([GhosttyTerminal].self, from: Data(result.output.utf8))
    }

    /// Runs one command by name, with environment overrides, a deadline and
    /// an output bound. Injectable so the herdr-core query's exact invocation
    /// is testable without a core.
    package typealias CommandRunner = (
        _ executable: String,
        _ arguments: [String],
        _ environment: [String: String],
        _ timeout: TimeInterval,
        _ maximumOutputBytes: Int
    ) throws -> BoundedProcessResult

    /// Reads one terminal from herdr-core: `herdr-core get --json -- <id>`
    /// against the recorded core socket, from a fixed executable location,
    /// with a deadline and a bounded answer. The address is validated and
    /// separated from options; the socket travels as `HC_SOCKET`, herdr-core's
    /// own client override, never inside an argument. Nothing is launched
    /// unless a core is already listening on that socket. Failing to reach the
    /// core is told apart from the core answering without the terminal, so
    /// the cache backs off only what failed.
    package static func queryHerdrCoreTerminal(
        _ binding: HerdrCoreTerminalBinding,
        run: CommandRunner = runTrustedExecutable
    ) throws(HerdrCoreQueryError) -> HerdrCoreTerminal {
        guard binding.socketIsLiveForCurrentUser() else { throw .socketUnavailable }
        let result: BoundedProcessResult
        do {
            result = try run(
                "herdr-core",
                ["get", "--json", "--", binding.terminalID],
                ["HC_SOCKET": binding.socketPath],
                2,
                256 * 1_024
            )
        } catch {
            throw .socketUnavailable
        }
        guard result.status == 0 else { throw .terminalUnavailable }
        do {
            return try HerdrCoreTerminal.parse(result.output, for: binding)
        } catch {
            throw .terminalUnavailable
        }
    }

    package static func runTrustedExecutable(
        _ executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
        maximumOutputBytes: Int
    ) throws -> BoundedProcessResult {
        try BoundedProcessRunner.run(
            executableURL: try FocusActionRunner.executableURL(named: executable),
            arguments: arguments,
            environment: environment,
            timeout: timeout,
            maximumOutputBytes: maximumOutputBytes
        )
    }

    private static func run(
        _ executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) throws -> (status: Int32, output: String) {
        let result = try BoundedProcessRunner.run(
            executableURL: URL(fileURLWithPath: executable),
            arguments: arguments,
            timeout: timeout
        )
        return (result.status, String(decoding: result.output, as: UTF8.self))
    }
}
