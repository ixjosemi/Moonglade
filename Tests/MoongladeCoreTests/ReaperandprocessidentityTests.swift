import Darwin
import Foundation

import MoongladeCore

// MARK: - Process command cache and exec

func testCommandCacheRereadsAProcessThatExecs() throws {
    // exec keeps the pid and kernel start time but replaces the executable
    // and argv; the kernel renames the process, so the name is in the key.
    let cache = ProcessCommandCache()
    let identity = ProcessIdentity(processID: 4242, kernelStartTimeMicroseconds: 1)
    var reads = 0
    let scan = cache.beginScan()
    _ = cache.command(for: identity, executableName: "zsh", scanToken: scan) {
        reads += 1
        return ProcessCommand(executablePath: "/bin/zsh", leadingArguments: ["zsh"])
    }
    let afterExec = cache.command(for: identity, executableName: "claude", scanToken: scan) {
        reads += 1
        return ProcessCommand(executablePath: "/usr/local/bin/claude", leadingArguments: ["claude"])
    }
    try expect(reads, equals: 2, "an exec'd process is read again")
    try expect(afterExec.executablePath, equals: "/usr/local/bin/claude", "the post-exec command wins")
}

func testScannerDetectsAnAgentAShellExecsInto() throws {
    // `exec claude` in a shell the scanner has already seen keeps the pid
    // and start time. A cache keyed by those alone kept serving the shell's
    // command line, so the agent was never detected and its hook document
    // was reaped as stale.
    let rootDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("moonglade-exec-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootDirectory) }
    let agent = rootDirectory.appendingPathComponent("claude")
    try FileManager.default.createSymbolicLink(at: agent, withDestinationURL: URL(fileURLWithPath: "/bin/sleep"))
    let shell = Process()
    shell.executableURL = URL(fileURLWithPath: "/bin/bash")
    shell.arguments = ["-c", #"read line; exec "$0" 300"#, agent.path]
    let input = Pipe()
    shell.standardInput = input
    try shell.run()
    defer {
        shell.terminate()
        shell.waitUntilExit()
    }
    let scanner = SystemProcessScanner(ghosttyTerminalSource: { nil })
    let pid = shell.processIdentifier

    let beforeExec = try scanner.basicActiveProcesses().contains { $0.processID == pid }
    input.fileHandleForWriting.write(Data("go\n".utf8))
    var afterExec: DetectedAgentProcess?
    let deadline = Date().addingTimeInterval(3)
    repeat {
        afterExec = try scanner.basicActiveProcesses().first { $0.processID == pid }
        if afterExec == nil { usleep(50_000) }
    } while afterExec == nil && Date() < deadline

    try expect(beforeExec, equals: false, "the shell is not an agent")
    try expect(afterExec?.tool, equals: .claude, "the same pid is detected once it execs the agent")
}

func testCachedArgumentsAreBoundedByThePathLimit() throws {
    // Only basenames and short subcommands are ever classified, so a long
    // prompt passed on the command line must not be held for the life of
    // the process.
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = ["-c", "read line; :", String(repeating: "x", count: 100_000)]
    process.standardInput = Pipe()
    try process.run()
    defer {
        process.terminate()
        process.waitUntilExit()
    }

    let command = SystemProcessScanner.readCommand(ofProcess: process.processIdentifier)

    try expect(command.leadingArguments.first, equals: "/bin/bash", "argv[0] is read")
    try expect(command.leadingArguments.count, equals: 4, "the long argument is still read")
    try expect(
        command.leadingArguments.allSatisfy { $0.utf8.count <= Int(MAXPATHLEN) },
        equals: true,
        "no cached argument exceeds the path limit"
    )
}

// MARK: - Bounded process runner

private func openDescriptors() -> Set<Int32> {
    Set((0..<Int32(getdtablesize())).filter { Darwin.fcntl($0, F_GETFD) != -1 })
}

private func descriptorsEventuallyClose(_ descriptors: Set<Int32>) -> Bool {
    let deadline = Date().addingTimeInterval(5)
    while !openDescriptors().intersection(descriptors).isEmpty, Date() < deadline {
        usleep(50_000)
    }
    return openDescriptors().intersection(descriptors).isEmpty
}

func testTheOutputReaderOwnsItsDescriptorUntilTheOrphanLetsGo() throws {
    // An orphan that inherited stdout keeps the reader parked after the run
    // returns. Closing the read end from under it would let the descriptor
    // number be recycled beneath a read still in flight, so the reader keeps
    // it open and closes it itself once the orphan exits.
    let before = openDescriptors()
    let result = try BoundedProcessRunner.run(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "echo ready; sleep 2 &"],
        timeout: 3
    )
    let held = openDescriptors().subtracting(before)

    try expect(String(decoding: result.output, as: UTF8.self), equals: "ready\n", "output is returned")
    try expect(held.isEmpty, equals: false, "the parked reader still owns the read end")
    try expect(descriptorsEventuallyClose(held), equals: true, "the reader closes it once the orphan exits")
}

func testALaunchFailureClosesBothEndsOfThePipe() throws {
    let before = openDescriptors()
    do {
        _ = try BoundedProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/nonexistent/moonglade-missing-tool"),
            arguments: [],
            timeout: 1
        )
        throw TestFailure.expectation("a missing executable was launched")
    } catch let failure as TestFailure {
        throw failure
    } catch {
        // The launch error itself is the expected outcome.
    }
    let deadline = Date().addingTimeInterval(2)
    while !openDescriptors().subtracting(before).isEmpty, Date() < deadline {
        usleep(20_000)
    }
    try expect(openDescriptors().subtracting(before), equals: [], "no pipe descriptor outlives a failed launch")
}

