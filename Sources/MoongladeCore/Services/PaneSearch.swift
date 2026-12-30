import Darwin
import Foundation

/// What one element of a window is, as far as finding a session in it goes.
public struct WindowItem<Element: Hashable> {
    public enum Kind: Sendable {
        case window
        /// One of a tab group's tabs.
        case tab
        /// Text that is only shown: a row of a sidebar, a drawn tab.
        case label
        case button
        /// Only holds others: a group, a list, a tab bar.
        case container
        /// Anything else. A link, a checkbox or a menu acts on its own, a web
        /// page can say anything, and a text area is someone's or some
        /// program's. None is named, looked into or opened.
        case other
    }

    public let kind: Kind
    /// How the element names itself. Empty for a container and for the rest.
    public let texts: [String]
    public let children: [Element]

    public init(kind: Kind, texts: [String], children: [Element]) {
        self.kind = kind
        self.texts = texts
        self.children = children
    }
}

/// The windows of one running app and the way to act on what they show. The
/// app target answers with Accessibility, which this module does not link.
public protocol HostWindows<Element> {
    associatedtype Element: Hashable
    /// Whether macOS lets Moonglade see them at all.
    var areReadable: Bool { get }
    /// The windows macOS tells of, the focused one first.
    func windows() -> [Element]
    func focusedWindow() -> Element?
    func item(_ element: Element) -> WindowItem<Element>?
    /// Raises a window, selects a tab, or clicks a label or a button. False
    /// when it could not, as while the element is off the screen.
    func open(_ element: Element) -> Bool
    /// Whether a key or a button was pressed since `date`.
    func userActed(since date: Date) -> Bool
}

/// The process whose terminal the host shows. The kernel is asked for that
/// terminal right before it is written to: what is on record, or what tmux
/// says, is not proof enough.
package struct TerminalOwner: Equatable {
    package let processID: pid_t
    package let identity: ProcessIdentity?
    /// The terminal it has to be, when something else named it.
    package let tty: String?

    package init(processID: pid_t, identity: ProcessIdentity?, tty: String?) {
        self.processID = processID
        self.identity = identity
        self.tty = tty
    }

    package var terminal: String? {
        guard identity == nil || SystemProcessScanner.processIdentity(of: processID) == identity,
              let terminal = SystemProcessScanner.controllingTTY(of: processID),
              tty == nil || tty == terminal else { return nil }
        return terminal
    }
}

/// What a session goes by in a window of its host.
package struct PaneNames: Equatable {
    package let owner: TerminalOwner?
    /// The title the session is known to have, when it is known to be its own.
    package private(set) var title: String?
    /// The best guess at what its terminal is titled now, to put back when the
    /// host never showed it.
    package private(set) var label: String
    /// Where herdr-core keeps the terminal, whose title it can tell.
    private let herdrCore: HerdrCoreTerminalBinding?

    package init(owner: TerminalOwner?, title: String?, label: String, herdrCore: HerdrCoreTerminalBinding? = nil) {
        self.owner = owner
        self.title = title
        self.label = label
        self.herdrCore = herdrCore
    }

    /// With the title of this moment: an agent at work changes it every few
    /// seconds, and the one on record is older.
    package func current(
        _ query: (HerdrCoreTerminalBinding) -> String? = { try? SystemProcessScanner.queryHerdrCoreTerminal($0).title }
    ) -> PaneNames {
        guard let title = herdrCore.flatMap(query) else { return self }
        var names = self
        names.title = title
        names.label = title
        return names
    }
}

/// Finds a session in an app that offers no way to select one, by what every
/// app shows: a name. Either the session's own title is there, once, or its
/// terminal is given one that nothing else has.
package struct PaneSearch<Windows: HostWindows> {
    package enum Arrival {
        /// The focused window carries the session's mark.
        case confirmed
        /// The one element that names the session was opened. Nothing says
        /// what the app did with it.
        case opened
        /// The user went on with something else, and is left there.
        case interrupted
    }

    private typealias Element = Windows.Element
    private typealias Item = WindowItem<Element>

    private let windows: Windows
    private let patience: TimeInterval
    private let pause: TimeInterval
    /// A web page or a long conversation can have any number of elements.
    private let maximumElements = 2_000

    package init(_ windows: Windows, patience: TimeInterval = 2, pause: TimeInterval = 0.05) {
        self.windows = windows
        self.patience = patience
        self.pause = pause
    }

    /// `write` sends text to the session's terminal and leaves room for as many
    /// bytes more; nil when it has none.
    package func open(_ names: PaneNames, write: ((String, Int) -> Bool)?) throws -> Arrival {
        guard windows.areReadable else { throw FocusError.accessibilityNotAllowed }
        let start = Date()
        let end = start.addingTimeInterval(patience)
        let (unmarked, isWhole) = look(until: end)
        guard !windows.userActed(since: start) else { return .interrupted }
        if isWhole, let title = titled(names.title, in: unmarked), open(title, since: start) { return .opened }

        let mark = SessionMark(label: names.label)
        var isMarked = false
        var original: String?
        defer {
            if isMarked, let write { mark.remove(restoring: original, write: write) }
        }
        // What each element said last, with the mark and without it.
        var plain = Dictionary(unmarked.map { ($0.element, $0.item.texts) }, uniquingKeysWith: { first, _ in first })
        var carriers: [Element: [String]] = [:]
        var hasOpened = false
        var deadline = end
        var nextMark = start
        while Date() < deadline {
            // Written again and again, because an agent at work keeps retitling
            // its terminal, but not on every look: Ghostty shows a title only
            // once it has stayed the same for 75 ms.
            if let write, Date() >= nextMark, write((isMarked ? "" : SessionMark.saveTitle) + mark.sequence, SessionMark.removalSize) {
                isMarked = true
                nextMark = Date().addingTimeInterval(patience / 13)
            }
            usleep(UInt32(pause * 1_000_000))
            let (shown, isWhole) = look(until: deadline, for: mark)
            let marked = shown.filter { mark.names($0.item) }
            // Once a tab is opened, its window said another one's title before.
            if original == nil, !hasOpened {
                original = marked.lazy.compactMap { found -> String? in
                    plain[found.element].flatMap { mark.replaced(in: found.item.texts, before: $0) }
                }.first
            }
            guard !windows.userActed(since: start) else { return .interrupted }
            for found in marked { carriers[found.element] = found.item.texts }
            for found in shown where !mark.names(found.item) {
                plain[found.element] = found.item.texts
                // The agent wrote a newer title over the mark.
                if let carried = carriers[found.element],
                   let newer = mark.replaced(in: carried, before: found.item.texts) {
                    original = newer
                    nextMark = start
                }
            }
            if let focused = windows.focusedWindow(), marked.contains(where: { $0.element == focused }) {
                return .confirmed
            }
            guard !hasOpened else { continue }
            if let target = marked.first ?? (isWhole ? titled(names.title, in: shown) : nil), open(target, since: start) {
                hasOpened = true
                // The app gets a moment to show it.
                deadline = Date().addingTimeInterval(patience / 4)
            }
        }
        guard hasOpened else { throw FocusError.sessionNotShown }
        return .opened
    }

    private struct Found {
        let element: Element
        let item: Item
        let isInButton: Bool
        let window: Element?
    }

    /// A look at a busy app takes long enough for the user to have moved on,
    /// or the app to say something else there.
    private func open(_ target: Found, since start: Date) -> Bool {
        guard let now = windows.item(target.element), now.kind == target.item.kind, now.texts == target.item.texts,
              !windows.userActed(since: start) else { return false }
        // First, because a tab chosen in a window behind stays behind, and one
        // raised later may go back to the tab it had.
        if let window = target.window, window != windows.focusedWindow() { _ = windows.open(window) }
        return windows.open(target.element)
    }

    /// Level by level, so tabs and sidebars come before what they lead to.
    /// Ends where the mark is: an agent may be about to write over it. Not whole
    /// when time ran out: a title seen once by then may be there twice.
    private func look(until end: Date, for mark: SessionMark? = nil) -> (found: [Found], isWhole: Bool) {
        var found: [Found] = []
        var seen: Set<Element> = []
        var queue: [(element: Element, isInButton: Bool, window: Element?)] = windows.windows().map { ($0, false, nil) }
        var next = 0
        while next < queue.count, seen.count < maximumElements {
            guard Date() < end else { return (found, false) }
            let (element, isInButton, window) = queue[next]
            next += 1
            guard seen.insert(element).inserted, let item = windows.item(element) else { continue }
            found.append(Found(element: element, item: item, isInButton: isInButton, window: window))
            if mark?.names(item) == true { break }
            guard item.kind != .other else { continue }
            for child in item.children {
                queue.append((child, isInButton || item.kind == .button, item.kind == .window ? element : window))
            }
        }
        return (found, true)
    }

    /// The one tab, label or window that says exactly the session's title. A
    /// title is the agent's to choose, so it never opens what could say the
    /// same and do anything, a button or text with a link in it, and a short
    /// one names nothing.
    private func titled(_ title: String?, in found: [Found]) -> Found? {
        guard let title, ShownTitle.withoutSigns(title).count >= 8 else { return nil }
        let places = found.filter { [.window, .tab, .label].contains($0.item.kind) && !$0.isInButton }
        // One cut short is only looked for when none is whole.
        for shows in [ShownTitle.isWhole, ShownTitle.isCut] {
            var matches = places.filter { $0.item.texts.contains { shows($0, title) } }
            // A window is titled like the tab in use in it: that is one session.
            let holders = Set(matches.compactMap(\.window))
            matches.removeAll { $0.item.kind == .window && holders.contains($0.element) }
            guard let match = matches.first else { continue }
            return matches.count == 1 && (match.item.kind != .label || match.item.children.isEmpty) ? match : nil
        }
        return nil
    }
}

/// What an app makes of a title: it may put a sign for how the session is before
/// or after it, as agents do too, and cut it short.
private enum ShownTitle {
    static func isWhole(_ text: String, _ title: String) -> Bool { withoutSigns(text) == withoutSigns(title) }

    /// Cut to fewer than 16 characters it could be too many things.
    static func isCut(_ text: String, _ title: String) -> Bool {
        let shown = withoutSigns(text)
        guard let ellipsis = ["…", "..."].first(where: shown.hasSuffix) else { return false }
        let start = withoutSigns(String(shown.dropLast(ellipsis.count)))
        return start.count >= 16 && withoutSigns(title).unicodeScalars.starts(with: start.unicodeScalars)
    }

    /// Only a sign that stands apart is one: "C++" is not "C".
    static func withoutSigns(_ text: String) -> String {
        func isSign(_ part: Substring) -> Bool {
            !part.contains("…") && !part.hasSuffix("...") && !part.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains)
        }
        let parts = text.split(whereSeparator: \.isWhitespace)
        return parts.drop(while: isSign).reversed().drop(while: isSign).reversed().joined(separator: " ")
    }
}

/// A title that only one terminal has. Its code is made of characters without
/// width, so a tab looks the same while it carries one, and comes first,
/// because a host cuts a long title at its end.
package struct SessionMark {
    /// Saves the title in the terminals that can, which is not all of them.
    package static let saveTitle = "\u{1B}[22;0t"
    private static let longestTitle = 700
    /// What taking the mark away may need, so that a terminal that stops
    /// reading does not keep it.
    package static let removalSize = longestTitle + 20
    private static let recoverTitle = "\u{1B}[23;0t"

    package let text: String
    private let code: String
    private let label: String

    package init(label: String) {
        let bits = UInt32.random(in: .min ... .max)
        code = (0..<32).map { bits >> $0 & 1 == 1 ? "\u{200B}" : "\u{2060}" }.joined()
        // Ghostty ignores a title of 256 bytes or more.
        var label = HerdrCoreTerminal.validTitle(label) ?? ""
        while label.utf8.count > 150 { label.removeLast() }
        self.label = label
        text = code + label
    }

    package var sequence: String { Self.title(text) }

    /// A window or a tab may add something of its own to the title. A label
    /// or a button that says more than it, as "Close …" would, is another
    /// thing.
    package func names<Element>(_ item: WindowItem<Element>) -> Bool {
        switch item.kind {
        case .window, .tab: item.texts.contains { $0.range(of: code, options: .literal) != nil }
        case .label, .button:
            !item.texts.isEmpty && item.texts.allSatisfy {
                $0.unicodeScalars.elementsEqual(text.unicodeScalars) || item.kind == .label && isCut($0)
            }
        case .container, .other: false
        }
    }

    /// Whether a label shows the start of it, with the whole code in it: a title
    /// without the code is any session's.
    private func isCut(_ shown: String) -> Bool {
        guard let ellipsis = ["…", "..."].first(where: shown.hasSuffix) else { return false }
        let start = shown.unicodeScalars.dropLast(ellipsis.unicodeScalars.count)
        return start.starts(with: code.unicodeScalars) && text.unicodeScalars.starts(with: start)
    }

    /// The title the mark took the place of: what the same element said in the
    /// same place, less what its app puts around a title.
    package func replaced(in texts: [String], before: [String]) -> String? {
        guard texts.count == before.count else { return nil }
        for (shown, old) in zip(texts, before) {
            guard let range = shown.range(of: text, options: .literal) else { continue }
            let (prefix, suffix) = (shown[..<range.lowerBound], shown[range.upperBound...])
            guard let start = prefix.isEmpty ? old.startIndex : old.range(of: prefix, options: [.literal, .anchored])?.upperBound,
                  let end = suffix.isEmpty
                    ? old.endIndex : old.range(of: suffix, options: [.literal, .anchored, .backwards])?.lowerBound,
                  start < end else { continue }
            let title = String(old[start..<end])
            // It was in the terminal already, so an emoji made of several or a
            // mark for the writing direction goes back as it was.
            guard title.utf8.count <= Self.longestTitle, !title.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
            else { continue }
            return title
        }
        return nil
    }

    /// What the host showed is exact, and may be newer than what a terminal
    /// saved. Failing that, the title is right in the terminals that saved it,
    /// and elsewhere says the label until the agent writes its own again.
    package func remove(restoring original: String?, write: (String, Int) -> Bool) {
        let sequence = original.map { Self.recoverTitle + Self.title($0) } ?? Self.title(label) + Self.recoverTitle
        for _ in 0..<10 {
            if write(sequence, 0) { return }
            usleep(20_000)
        }
    }

    private static func title(_ text: String) -> String { "\u{1B}]0;\(text)\u{07}" }
}

/// Writes to a terminal without becoming part of it or waiting for it.
package final class TerminalWriter {
    /// `TIOCOUTQ`, a macro Swift does not import: what waits to be read.
    private static let queuedOutput: UInt = 0x4004_7473
    private let descriptor: Int32

    /// Nil unless the path is a terminal of this user.
    package init?(tty: String) {
        guard tty.range(of: "^/dev/tty[A-Za-z0-9]+$", options: .regularExpression) != nil else { return nil }
        let opened = Darwin.open(tty, O_WRONLY | O_NOCTTY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { return nil }
        var metadata = stat()
        guard fstat(opened, &metadata) == 0, metadata.st_uid == getuid(), isatty(opened) == 1 else {
            Darwin.close(opened)
            return nil
        }
        descriptor = opened
    }

    deinit { Darwin.close(descriptor) }

    /// In one call, so what the agent prints meanwhile lands before or after,
    /// and only when it fits with `room` to spare: a title left open would
    /// swallow what comes next. A terminal takes at least 1,280 bytes before it
    /// makes one wait.
    package func write(_ text: String, leaving room: Int = 0) -> Bool {
        let bytes = Array(text.utf8)
        var queued: Int32 = 0
        guard ioctl(descriptor, Self.queuedOutput, &queued) == 0, Int(queued) + bytes.count + room <= 1_024 else { return false }
        return bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) } == bytes.count
    }
}
