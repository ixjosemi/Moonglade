import Darwin
import Foundation

/// The conversation between a waiting permission hook and the app.
///
/// One connection carries one message: a request, answered on that same
/// connection or not at all, or news that takes requests off the panel. No
/// message decides a request by naming it, so nothing that reaches the socket
/// can answer somebody else's.
package enum PermissionWire {
    static let version = 1
    /// What the hook reads from Claude Code, and the app accepts of it.
    package static let maximumPayloadBytes = BoundedInput.maximumPayloadSize
    /// Base64 grows the payload by a third; the rest is the envelope.
    static let maximumRequestBytes = (maximumPayloadBytes + 2) / 3 * 4 + 1_024
    static let maximumAnswerBytes = 1_024
    static let headerBytes = 4

    package enum Message: Codable, Equatable, Sendable {
        case request(agentProcessID: Int32, payload: Data)
        case withdrawal(InteractionWithdrawal)
    }

    package enum Answer: Codable, Equatable, Sendable {
        case allow
        case deny
        case suggestion(index: Int)

        init(_ decision: InteractionDecision) {
            switch decision {
            case .allowOnce: self = .allow
            case .deny: self = .deny
            case let .suggestion(index): self = .suggestion(index: index)
            }
        }

        var decision: InteractionDecision {
            switch self {
            case .allow: .allowOnce
            case .deny: .deny
            case let .suggestion(index): .suggestion(index: index)
            }
        }
    }

    private struct Envelope<Body: Codable>: Codable {
        let version: Int
        let body: Body
    }

    /// A 4-byte big-endian length, then that much JSON.
    package static func frame<Body: Codable>(_ body: Body) throws -> Data {
        let encoder = JSONEncoder()
        // An escaped slash would double a base64 payload made of them.
        encoder.outputFormatting = .withoutEscapingSlashes
        let json = try encoder.encode(Envelope(version: version, body: body))
        return withUnsafeBytes(of: UInt32(json.count).bigEndian) { Data($0) } + json
    }

    /// The JSON of a complete frame, or nil while more bytes are due. Throws
    /// when no further byte could make it a frame worth reading.
    static func completeFrame(in buffer: Data, maximumBytes: Int) throws -> Data? {
        guard buffer.count >= headerBytes else { return nil }
        let length = buffer.prefix(headerBytes).reduce(0) { $0 << 8 | Int($1) }
        guard (1...maximumBytes).contains(length), buffer.count <= headerBytes + length else {
            throw PermissionSocketError.malformedFrame
        }
        return buffer.count == headerBytes + length ? buffer.dropFirst(headerBytes) : nil
    }

    static func decode<Body: Codable>(_ body: Body.Type, from json: Data) throws -> Body {
        let envelope = try JSONDecoder().decode(Envelope<Body>.self, from: json)
        guard envelope.version == version else { throw PermissionSocketError.malformedFrame }
        return envelope.body
    }
}

package enum PermissionSocketError: Error, Equatable, Sendable {
    case pathTooLong
    /// Something that is not a socket of this user sits at the path.
    case pathOccupied
    case malformedFrame
}

/// The app's end. Every connection is served by events on one private queue,
/// so one that stalls costs the others nothing.
package final class PermissionSocketServer: @unchecked Sendable {
    /// Every request the panel can hold, and as many short-lived withdrawals.
    static let maximumConnections = 64

    package typealias MessageHandler = (Connection, PermissionWire.Message) -> Void

    private let path: String
    private let readDeadline: TimeInterval
    private let onMessage: MessageHandler
    private let queue = DispatchQueue(label: "com.moonglade.permission-socket", qos: .userInitiated)
    private let listener: DispatchSourceRead
    private let identity: (device: dev_t, inode: ino_t)
    private var connections: [ObjectIdentifier: Connection] = [:]

    /// Listens as soon as it exists. `onMessage` runs on the private queue.
    package init(
        socketURL: URL,
        readDeadline: TimeInterval = 2,
        onMessage: @escaping MessageHandler
    ) throws {
        path = socketURL.path
        self.readDeadline = readDeadline
        self.onMessage = onMessage
        var address = try UnixSocket.address(of: path)
        try Self.removeStaleSocket(at: path)

        let descriptor = try UnixSocket.open()
        var isBound = false
        do {
            guard UnixSocket.call(&address, { Darwin.bind(descriptor, $0, $1) }) == 0 else {
                throw UnixSocket.lastError()
            }
            isBound = true
            // The mode is set before listening: until then every connect is
            // refused, so the socket is never reachable under a wider one.
            var metadata = stat()
            guard Darwin.chmod(path, S_IRUSR | S_IWUSR) == 0,
                  Darwin.lstat(path, &metadata) == 0,
                  Darwin.listen(descriptor, SOMAXCONN) == 0 else {
                throw UnixSocket.lastError()
            }
            identity = (metadata.st_dev, metadata.st_ino)
        } catch {
            if isBound { _ = Darwin.unlink(path) }
            _ = Darwin.close(descriptor)
            throw error
        }

        listener = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        listener.setCancelHandler { _ = Darwin.close(descriptor) }
        listener.setEventHandler { [weak self] in self?.acceptConnections(on: descriptor) }
        listener.resume()
    }

    /// Closes every connection undecided and removes the socket, unless the
    /// path has come to hold another one. Must run once, before release.
    package func stop() {
        queue.sync {
            listener.cancel()
            connections.values.forEach { $0.finish(answering: nil) }
        }
        var metadata = stat()
        guard Darwin.lstat(path, &metadata) == 0,
              metadata.st_dev == identity.device,
              metadata.st_ino == identity.inode else { return }
        _ = Darwin.unlink(path)
    }

    /// A crash leaves the socket file behind, and bind refuses an existing
    /// path. SingleInstanceLock rules out a second app still serving it.
    private static func removeStaleSocket(at path: String) throws {
        var metadata = stat()
        guard Darwin.lstat(path, &metadata) == 0 else {
            guard errno == ENOENT else { throw UnixSocket.lastError() }
            return
        }
        guard UnixSocket.isOwnSocket(metadata) else { throw PermissionSocketError.pathOccupied }
        guard Darwin.unlink(path) == 0 else { throw UnixSocket.lastError() }
    }

    private func acceptConnections(on listener: Int32) {
        while true {
            let descriptor = Darwin.accept(listener, nil, nil)
            guard descriptor >= 0 else {
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            guard connections.count < Self.maximumConnections,
                  UnixSocket.configure(descriptor),
                  UnixSocket.peerIsCurrentUser(descriptor) else {
                _ = Darwin.close(descriptor)
                continue
            }
            let connection = Connection(descriptor: descriptor, server: self)
            connections[ObjectIdentifier(connection)] = connection
            connection.startReading()
        }
    }

    /// One client. Everything but `close` belongs to the server's queue.
    package final class Connection: @unchecked Sendable {
        private let descriptor: Int32
        private let queue: DispatchQueue
        private let source: DispatchSourceRead
        private weak var server: PermissionSocketServer?
        private var buffer = Data()
        private var isWaiting = false
        private var isFinished = false
        /// Called once if the client goes away while it waits for an answer.
        package var onDisconnect: (() -> Void)?

        fileprivate init(descriptor: Int32, server: PermissionSocketServer) {
            self.descriptor = descriptor
            self.server = server
            queue = server.queue
            source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: server.queue)
            source.setCancelHandler { _ = Darwin.close(descriptor) }
        }

        /// Nil once the client is gone.
        package var peerProcessID: pid_t? {
            var processID = pid_t(0)
            var length = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &processID, &length) == 0,
                  processID > 0 else { return nil }
            return processID
        }

        /// Ends the conversation from any thread, with the answer if there is
        /// one. Whatever happened first wins; later calls do nothing.
        package func close(answering answer: PermissionWire.Answer? = nil) {
            queue.async { self.finish(answering: answer) }
        }

        fileprivate func startReading() {
            source.setEventHandler { [weak self] in self?.read() }
            source.resume()
            queue.asyncAfter(deadline: .now() + (server?.readDeadline ?? 0)) { [weak self] in
                guard let self, !self.isWaiting else { return }
                self.finish(answering: nil)
            }
        }

        fileprivate func finish(answering answer: PermissionWire.Answer?) {
            guard !isFinished else { return }
            isFinished = true
            onDisconnect = nil
            // An answer fits an empty socket buffer whole. If it somehow does
            // not, the client rejects the cut frame and decides nothing.
            if let answer, let frame = try? PermissionWire.frame(answer), UnixSocket.silenceSIGPIPE(descriptor) {
                _ = frame.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            }
            source.cancel()
            server?.connections[ObjectIdentifier(self)] = nil
        }

        private func read() {
            var chunk = [UInt8](repeating: 0, count: 64 * 1_024)
            while !isFinished {
                let count = Darwin.read(descriptor, &chunk, chunk.count)
                if count > 0 {
                    receive(chunk[..<count])
                } else if count == 0 {
                    return disconnected()
                } else if errno != EINTR {
                    if errno != EAGAIN { disconnected() }
                    return
                }
            }
        }

        private func receive(_ bytes: ArraySlice<UInt8>) {
            // Nothing may follow the one message.
            guard !isWaiting else { return disconnected() }
            buffer.append(contentsOf: bytes)
            do {
                guard let json = try PermissionWire.completeFrame(
                    in: buffer,
                    maximumBytes: PermissionWire.maximumRequestBytes
                ) else { return }
                let message = try PermissionWire.decode(PermissionWire.Message.self, from: json)
                buffer = Data()
                isWaiting = true
                server?.onMessage(self, message)
            } catch {
                finish(answering: nil)
            }
        }

        private func disconnected() {
            let onDisconnect = onDisconnect
            finish(answering: nil)
            onDisconnect?()
        }
    }
}

/// The hook's end. Whatever goes wrong here reads as "no decision".
package struct PermissionSocketClient {
    /// Claude Code gives the hook 3600 seconds; this leaves first.
    package static let answerTimeout: TimeInterval = 3_590
    private static let requestSendTimeout: TimeInterval = 5
    /// Every finished tool call waits for this one.
    private static let withdrawalTimeout: TimeInterval = 0.25

    private let socketURL: URL

    package init(socketURL: URL) {
        self.socketURL = socketURL
    }

    /// Waits for the panel's decision on one request. Nil when there is none:
    /// no app, a refusal, a timeout, or `isAbandoned`, asked every second,
    /// saying that nobody is left to hear it.
    package func decision(
        on payload: Data,
        agentProcessID: Int32,
        timeout: TimeInterval = answerTimeout,
        isAbandoned: () -> Bool
    ) -> InteractionDecision? {
        let deadline = DispatchTime.now() + timeout
        guard let descriptor = connect() else { return nil }
        defer { _ = Darwin.close(descriptor) }
        guard let frame = try? PermissionWire.frame(
            PermissionWire.Message.request(agentProcessID: agentProcessID, payload: payload)
        ), send(frame, to: descriptor, until: .now() + Self.requestSendTimeout) else { return nil }

        var received = Data()
        while DispatchTime.now() < deadline, !isAbandoned() {
            let tick = min(deadline, .now() + 1)
            guard Self.wait(for: POLLIN, on: descriptor, until: tick) else { continue }
            var chunk = [UInt8](repeating: 0, count: PermissionWire.maximumAnswerBytes)
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count < 0, errno == EAGAIN || errno == EINTR { continue }
            guard count > 0 else { return nil }
            received.append(contentsOf: chunk[..<count])
            do {
                guard let json = try PermissionWire.completeFrame(
                    in: received,
                    maximumBytes: PermissionWire.maximumAnswerBytes
                ) else { continue }
                return try PermissionWire.decode(PermissionWire.Answer.self, from: json).decision
            } catch {
                return nil
            }
        }
        return nil
    }

    /// Tells the app what a lifecycle hook settled. `withdrawal` is only
    /// evaluated once the app has answered the connection, so a finished call
    /// whose input runs to megabytes is not parsed again for a feature that is
    /// off, or for a socket that a crash left behind.
    package func send(_ withdrawal: @autoclosure () -> InteractionWithdrawal?) {
        guard let descriptor = connect() else { return }
        defer { _ = Darwin.close(descriptor) }
        guard let withdrawal = withdrawal(),
              let frame = try? PermissionWire.frame(PermissionWire.Message.withdrawal(withdrawal)) else { return }
        _ = send(frame, to: descriptor, until: .now() + Self.withdrawalTimeout)
    }

    /// A Unix-domain connect completes or is refused at once, so only sending
    /// and waiting need a deadline.
    private func connect() -> Int32? {
        guard UnixSocket.isOwnSocket(atPath: socketURL.path),
              var address = try? UnixSocket.address(of: socketURL.path),
              let descriptor = try? UnixSocket.open() else { return nil }
        guard UnixSocket.silenceSIGPIPE(descriptor),
              UnixSocket.call(&address, { Darwin.connect(descriptor, $0, $1) }) == 0,
              UnixSocket.peerIsCurrentUser(descriptor) else {
            _ = Darwin.close(descriptor)
            return nil
        }
        return descriptor
    }

    private func send(_ data: Data, to descriptor: Int32, until deadline: DispatchTime) -> Bool {
        var remaining = data[...]
        while !remaining.isEmpty {
            let count = remaining.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                remaining = remaining.dropFirst(count)
            } else if errno == EAGAIN {
                guard Self.wait(for: POLLOUT, on: descriptor, until: deadline) else { return false }
            } else if errno != EINTR {
                return false
            }
        }
        return true
    }

    private static func wait(for events: Int32, on descriptor: Int32, until deadline: DispatchTime) -> Bool {
        let now = DispatchTime.now()
        guard now < deadline else { return false }
        let milliseconds = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1
        var entry = pollfd(fd: descriptor, events: Int16(events), revents: 0)
        return Darwin.poll(&entry, 1, Int32(clamping: milliseconds)) > 0
    }
}

/// What the hooks Claude Code runs need from the socket.
extension PermissionSocketClient {
    /// The bytes to print for a `PermissionRequest` hook, nil to print none.
    package func claudeResponse(to payload: Data, agentProcessID: Int32) -> Data? {
        // Claude leaves this hook running when it exits abruptly, and nobody
        // reads what it prints then.
        let parent = getppid()
        guard parent > 1, let agent = SystemProcessScanner.processIdentity(of: agentProcessID) else { return nil }
        return decision(on: payload, agentProcessID: agentProcessID) {
            getppid() != parent || SystemProcessScanner.processIdentity(of: agentProcessID) != agent
        }.flatMap { ClaudePermissionRequest.response(to: payload, decision: $0) }
    }

    private static let settlingEvents: Set<String> = [
        "PostToolUse", "PostToolUseFailure", "Stop", "StopFailure", "UserPromptSubmit", "SessionEnd",
    ]

    /// Takes off the panel what a lifecycle event shows to be settled.
    package func reportClaudeEvent(_ event: String, payload: Data, agentProcessID: Int32) {
        guard Self.settlingEvents.contains(event) else { return }
        send(Self.withdrawal(forClaudeEvent: event, payload: payload, agentProcessID: agentProcessID))
    }

    package static func withdrawal(
        forClaudeEvent event: String,
        payload: Data,
        agentProcessID: Int32
    ) -> InteractionWithdrawal? {
        guard settlingEvents.contains(event),
              let input = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let sessionID = input["session_id"] as? String else { return nil }
        let agentID = input["agent_id"] as? String
        let scope: InteractionWithdrawal.Scope
        switch event {
        case "SessionEnd":
            scope = .sessionEnded
        case "PostToolUse", "PostToolUseFailure":
            guard let toolName = input["tool_name"] as? String,
                  let toolInput = input["tool_input"] as? [String: Any] else { return nil }
            scope = .toolFinished(ToolCallFingerprint(toolName: toolName, toolInput: toolInput))
        default:
            // A subagent's turn says nothing about the main conversation,
            // which is all this scope covers.
            guard agentID == nil else { return nil }
            scope = .turnEnded
        }
        return InteractionWithdrawal(
            sessionID: sessionID,
            agentProcessID: agentProcessID,
            agentID: agentID,
            scope: scope
        )
    }
}

private enum UnixSocket {
    /// Throws rather than bind or reach a truncated path.
    static func address(of path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw PermissionSocketError.pathTooLong
        }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    static func call(
        _ address: inout sockaddr_un,
        _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) -> Int32 {
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func open() throws -> Int32 {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw lastError() }
        guard configure(descriptor) else {
            let error = lastError()
            _ = Darwin.close(descriptor)
            throw error
        }
        return descriptor
    }

    static func configure(_ descriptor: Int32) -> Bool {
        Darwin.fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0
            && Darwin.fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0
    }

    /// Fails on a socket whose peer has already closed, which is why the
    /// server asks for it only once there is something to write.
    static func silenceSIGPIPE(_ descriptor: Int32) -> Bool {
        var enabled: Int32 = 1
        return setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &enabled,
            socklen_t(MemoryLayout<Int32>.size)
        ) == 0
    }

    static func peerIsCurrentUser(_ descriptor: Int32) -> Bool {
        var user = uid_t(0)
        var group = gid_t(0)
        return getpeereid(descriptor, &user, &group) == 0 && user == getuid()
    }

    static func isOwnSocket(atPath path: String) -> Bool {
        var metadata = stat()
        return Darwin.lstat(path, &metadata) == 0 && isOwnSocket(metadata)
    }

    static func isOwnSocket(_ metadata: stat) -> Bool {
        metadata.st_mode & S_IFMT == S_IFSOCK && metadata.st_uid == getuid()
    }

    static func lastError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
