import Darwin
import Foundation

import MoongladeCore

// MARK: - A terminal app drawn in memory

/// An app whose elements are known by name. What each says may depend on the
/// title of a terminal, as a tab does.
private final class FakeWindows: HostWindows {
    struct Node {
        var kind: WindowItem<String>.Kind
        var texts: (FakeWindows) -> [String]
        var children: [String] = []
    }

    var nodes: [String: Node]
    var areReadable = true
    var focused: String?
    /// Whether the session's tab is the one its window shows.
    var tabIsInFront = false
    /// The title of the session's terminal, as the app last heard it.
    var title: String
    /// What came after the last mark was read from it.
    var retitles: ((FakeWindows) -> Void)?
    var opened: [String] = []
    /// How often opening fails before it works.
    var refusals = 0
    /// How many elements are read before the user goes on with something else.
    var interruptsAfterReads = Int.max
    /// What opening an element does to the app.
    var onOpen: (FakeWindows, String) -> Void = { windows, element in
        if element == "tab" { windows.tabIsInFront = true }
        if windows.nodes[element]?.kind == .window { windows.focused = element }
    }
    /// What the agent does while the app is being read.
    var onRead: ((FakeWindows) -> Void)?
    /// How long a title has to stay the same before the app shows it.
    var settling: TimeInterval = 0
    private var pending: (title: String, since: Date)?
    /// How long the app takes to answer about one element.
    var delay: useconds_t = 0
    private(set) var written: [String] = []
    private(set) var looks = 0
    private(set) var read: [String] = []

    init(title: String = "Untitled", _ nodes: [String: Node]) {
        self.title = title
        self.nodes = nodes
        focused = nodes["window"].map { _ in "window" }
    }

    func windows() -> [String] {
        looks += 1
        if let pending, Date().timeIntervalSince(pending.since) >= settling {
            title = pending.title
            self.pending = nil
        }
        retitles?(self)
        return nodes.filter { $0.value.kind == .window }.keys.sorted()
    }

    func focusedWindow() -> String? { focused }

    func item(_ element: String) -> WindowItem<String>? {
        read.append(element)
        onRead?(self)
        if delay > 0 { usleep(delay) }
        return nodes[element].map { WindowItem(kind: $0.kind, texts: $0.texts(self), children: $0.children) }
    }

    func open(_ element: String) -> Bool {
        guard refusals == 0 else {
            refusals -= 1
            return false
        }
        opened.append(element)
        onOpen(self, element)
        return true
    }

    func userActed(since date: Date) -> Bool { read.count >= interruptsAfterReads }

    /// Reads the one sequence that sets a title and ignores the rest.
    func write(_ text: String) -> Bool {
        written.append(text)
        if let start = text.range(of: "\u{1B}]0;", options: .literal),
           let end = text.range(of: "\u{07}", options: .literal, range: start.upperBound..<text.endIndex) {
            let written = String(text[start.upperBound..<end.lowerBound])
            if settling > 0 { pending = (written, Date()) } else { title = written }
        }
        return true
    }

    func search(
        _ names: PaneNames, terminal: Bool = true, patience: TimeInterval = 0.4
    ) throws -> PaneSearch<FakeWindows>.Arrival {
        try PaneSearch(self, patience: patience, pause: 0.001).open(names, write: terminal ? { text, _ in self.write(text) } : nil)
    }
}

private func says(_ texts: String...) -> (FakeWindows) -> [String] { { _ in texts } }

private let sessionNames = PaneNames(owner: nil, title: "Fix the login", label: "Fix the login")
private let untitledNames = PaneNames(owner: nil, title: nil, label: "Fix the login")

/// Two tabs in one window: the session's, whose label follows its terminal,
/// is behind another one.
private func tabbedApp(title: String = "✳ Fix the login") -> FakeWindows {
    let app = FakeWindows(title: title, [
        "window": .init(
            kind: .window,
            texts: { ["tester — \($0.tabIsInFront ? $0.title : "other") — 80×24"] },
            children: ["tabs", "screen"]
        ),
        "tabs": .init(kind: .container, texts: says(), children: ["other", "tab"]),
        "other": .init(kind: .tab, texts: says("other")),
        "tab": .init(kind: .tab, texts: { ["⌘2 " + $0.title] }),
        "screen": .init(kind: .other, texts: says("Fix the login")),
    ])
    return app
}

// MARK: - By the title it has

func testATitleShownOnceIsOpenedWithoutTouchingTheTerminal() throws {
    let app = FakeWindows([
        "window": .init(kind: .window, texts: says("This Mac"), children: ["row", "other", "composer"]),
        "row": .init(kind: .label, texts: says("Fix the login")),
        "other": .init(kind: .label, texts: says("Fix the login page")),
        "composer": .init(kind: .other, texts: says("Fix the login")),
    ])
    try expect(try app.search(sessionNames), equals: .opened, "nothing says what the app did with the click")
    try expect(app.opened, equals: ["row"], "the one element that says the title, and nothing that says more")
    try expect(app.written, equals: [], "a title that is already there needs no mark")
}

func testATitleNeverPressesAButton() throws {
    let title = "Delete everything"
    let ways: [(String, [String: FakeWindows.Node])] = [
        ("a button", ["inside": .init(kind: .button, texts: says(title))]),
        ("the text on one", [
            "inside": .init(kind: .button, texts: says(), children: ["text"]), "text": .init(kind: .label, texts: says(title)),
        ]),
        ("text with a link in it", [
            "inside": .init(kind: .label, texts: says(title), children: ["link"]), "link": .init(kind: .other, texts: says(title)),
        ]),
        ("a link, a checkbox or a page", [
            "inside": .init(kind: .other, texts: says(title), children: ["text"]), "text": .init(kind: .label, texts: says(title)),
        ]),
    ]
    for (name, nodes) in ways {
        let app = FakeWindows(nodes.merging(
            ["window": .init(kind: .window, texts: says("App"), children: ["inside"])], uniquingKeysWith: { first, _ in first }
        ))
        let names = PaneNames(owner: nil, title: title, label: title)
        try expectNotShown(app, names, terminal: false, "an agent chooses its title, and with it what would be opened: \(name)")
        try expect(app.opened, equals: [], name)
    }
}

func testWhatIsNotAPlaceForSessionsIsNotLookedInto() throws {
    let app = FakeWindows([
        "window": .init(kind: .window, texts: says("App"), children: ["draft"]),
        "draft": .init(kind: .other, texts: says(), children: ["typed"]),
        "typed": .init(kind: .label, texts: { [$0.title] }),
    ])
    try expectNotShown(app, sessionNames, "neither the title nor the mark counts inside a text area or a page")
    try expect(app.read.contains("typed"), equals: false, "what someone typed is never asked for")
}

func testATitleThatDoesNotTellSessionsApartOpensNothing() throws {
    let twice = FakeWindows([
        "window": .init(kind: .window, texts: says("App"), children: ["first", "second"]),
        "first": .init(kind: .label, texts: says("Fix the login")),
        "second": .init(kind: .label, texts: says("Fix the login")),
    ])
    try expectNotShown(twice, sessionNames, terminal: false, "two sessions, or a session and a heading")
    let short = FakeWindows([
        "window": .init(kind: .window, texts: says("App"), children: ["row"]),
        "row": .init(kind: .label, texts: says("Files")),
    ])
    try expectNotShown(short, PaneNames(owner: nil, title: "Files", label: "Files"), terminal: false, "a word names nothing")
    try expect(twice.opened + short.opened, equals: [], "neither is guessed at")

    twice.delay = 45_000
    try expectNotShown(twice, sessionNames, terminal: false, "time runs out before the second one is read")
    twice.delay = 85_000
    _ = try? twice.search(sessionNames, terminal: false)
    try expect(twice.opened, equals: [], "nor when it does in a later look, and the first is not taken for the only one")
}

func testAWindowTitledLikeItsTabIsOneSession() throws {
    let app = FakeWindows([
        "window": .init(kind: .window, texts: says("Fix the login"), children: ["row"]),
        "row": .init(kind: .label, texts: says("Fix the login")),
    ])
    try expect(try app.search(sessionNames), equals: .opened, "the window says what the tab in use in it says")
    try expect(app.opened, equals: ["row"], "and the tab is the one to open")

    app.nodes["window 2"] = .init(kind: .window, texts: says("App"), children: ["row 2"])
    app.nodes["row 2"] = .init(kind: .label, texts: says("Fix the login"))
    try expectNotShown(app, sessionNames, terminal: false, "a tab of another window is another session")
}

func testAShortenedTitleIsStillTheTitle() throws {
    func opens(_ shown: String, for title: String) throws -> Bool {
        let app = FakeWindows([
            "window": .init(kind: .window, texts: says("App"), children: ["row"]),
            "row": .init(kind: .label, texts: says(shown)),
        ])
        let names = PaneNames(owner: nil, title: title, label: title)
        return (try? app.search(names, terminal: false, patience: 0.02)) == .opened
    }
    let sidebar = "⠂ Check the session's title in the sidebar"
    for shown in [
        "Check the session's title in the sidebar ·", "✳ Check the session's title…", "Check the session's ti… ·",
        "Check the session's...", "Check the session's title …",
    ] {
        try expect(try opens(shown, for: sidebar), equals: true, "what an app makes of a title: \(shown)")
    }
    for shown in ["Check the session's title", "Check the…", "Check the session's title in the sidebar++", "Check the session's title… in the menu", "Close Check the session's title in the sidebar"] {
        try expect(try opens(shown, for: sidebar), equals: false, "something else, or too little to tell: \(shown)")
    }

    let app = FakeWindows([
        "window": .init(kind: .window, texts: says("App"), children: ["cut", "row"]),
        "cut": .init(kind: .label, texts: says("Fix the login page of…")),
        "row": .init(kind: .label, texts: says("Fix the login page of the shop")),
    ])
    let title = "Fix the login page of the shop"
    try expect(try app.search(PaneNames(owner: nil, title: title, label: title)), equals: .opened, "one is whole")
    try expect(app.opened, equals: ["row"], "so the one cut short is another session")

    let cutting = FakeWindows([
        "window": .init(kind: .window, texts: says("App"), children: ["row"]),
        "row": .init(kind: .label, texts: { [$0.title.count > 40 ? $0.title.prefix(40) + "…" : $0.title] }),
    ])
    try expect(try cutting.search(PaneNames(owner: nil, title: nil, label: title)), equals: .opened, "a mark comes first in a title")
    try expect(cutting.opened, equals: ["row"], "so it is still there")
    cutting.opened = []
    cutting.nodes["row"]?.kind = .button
    try expectNotShown(cutting, PaneNames(owner: nil, title: nil, label: title), "what a button goes on to say is not known")

    // Agents put a sign first, and an app that ignores marks may cut both.
    let unmarked = FakeWindows([
        "window": .init(kind: .window, texts: says("App"), children: ["first", "second", "link"]),
        "first": .init(kind: .label, texts: says("✳ Fix the login page of…")),
        "second": .init(kind: .label, texts: says("⠂ Fix the login page of…")),
        "link": .init(kind: .label, texts: says("Fix the login page of…"), children: ["target"]),
        "target": .init(kind: .other, texts: says()),
    ])
    let signed = PaneNames(owner: nil, title: "⠂ " + title, label: "⠂ " + title)
    try expectNotShown(unmarked, signed, "a title without the mark is any session's")
    unmarked.nodes["window"]?.children = ["link"]
    try expectNotShown(unmarked, signed, "or a link's")
    try expect(cutting.opened + unmarked.opened, equals: [], "so nothing is opened")
}

func testABigOrSlowAppDoesNotHoldTheSearch() throws {
    let rows = (0..<3_000).map { "row \($0)" }
    var nodes = Dictionary(uniqueKeysWithValues: rows.map { ($0, FakeWindows.Node(kind: .label, texts: says($0))) })
    nodes["window"] = .init(kind: .window, texts: says("App"), children: rows)
    let slow = FakeWindows(title: "✳ Real title", nodes)
    slow.delay = 1_000
    let start = Date()
    try expectNotShown(slow, sessionNames, "three seconds of answers")
    try expect(Date().timeIntervalSince(start) < 1.5, equals: true, "it stops when its time is over")
    try expect(slow.title, equals: "✳ Real title", "and a terminal it never got to mark keeps its title")

    nodes["row 10"]?.texts = says("Fix the login")
    nodes["row 2500"]?.texts = says("Fix the login")
    let big = FakeWindows(nodes)
    try expect(try big.search(sessionNames, terminal: false, patience: 30), equals: .opened, "found near the top")
    try expect(big.read.count, equals: 2_001, "a look ends at 2,000 elements, and the one to open is read again")
}

func testAWindowBehindComesForwardBeforeItsTabIsOpened() throws {
    let app = FakeWindows([
        "window": .init(kind: .window, texts: says("App")),
        "window 2": .init(kind: .window, texts: says("App"), children: ["row"]),
        "row": .init(kind: .label, texts: says("Fix the login")),
    ])
    try expect(try app.search(sessionNames), equals: .opened, "found in the window behind")
    try expect(app.opened, equals: ["window 2", "row"], "a tab chosen in a window behind stays behind")
}

// MARK: - By the mark it is given

func testAMarkedTabIsSelectedAndItsTitleComesBack() throws {
    let app = tabbedApp()
    try expect(try app.search(sessionNames), equals: .confirmed, "the window in front carries the mark")
    try expect(app.opened, equals: ["tab"], "one press, on the tab that carries it")
    try expect(app.title, equals: "✳ Fix the login", "the title is what the tab said before, without what the app adds")
}

func testASessionAlreadyInFrontIsLeftAlone() throws {
    let app = tabbedApp()
    app.tabIsInFront = true
    try expect(try app.search(sessionNames), equals: .confirmed, "the mark shows in the focused window")
    try expect(app.opened, equals: [], "so there is nothing to open")
    try expect(app.title, equals: "✳ Fix the login", "read off the window's own title")
}

func testAnAgentThatKeepsRetitlingIsStillFound() throws {
    let app = tabbedApp()
    // Its own title is back before the first mark is seen, and now and then.
    app.retitles = { if $0.looks % 5 == 2 { $0.title = "⠂ Fix the login" } }
    try expect(try app.search(sessionNames), equals: .confirmed, "the mark is written again")
}

func testAnAgentThatRetitlesWhileABigAppIsReadIsStillFound() throws {
    let app = tabbedApp()
    let rows = (0..<300).map { "row \($0)" }
    for row in rows { app.nodes[row] = .init(kind: .label, texts: says(row)) }
    app.nodes["tabs"]?.children += rows
    // Codex draws a spinner in its title, faster than all that is read.
    app.onRead = { if $0.read.count % 20 == 0 { $0.title = "⠂ Fix the login" } }
    try expect(try app.search(untitledNames), equals: .confirmed, "a look ends where the mark is")
}

func testATitleShownOnlyOnceItSettlesIsStillFound() throws {
    let app = tabbedApp()
    app.settling = 0.004
    try expect(try app.search(sessionNames), equals: .confirmed, "Ghostty waits for a title to stay the same")
    try expect(app.opened, equals: ["tab"], "the mark is not written so often that it never shows")
}

func testATitleWrittenDuringTheSearchIsTheOneThatStays() throws {
    let app = tabbedApp(title: "⠂ Fix the login")
    app.retitles = { if $0.looks == 3 { $0.title = "✳ Done" } }
    try expect(try app.search(untitledNames), equals: .confirmed, "the mark is written over it")
    try expect(app.title, equals: "✳ Done", "the agent will not write it twice")
    try expect(app.looks, equals: 4, "and the mark is back on the next look")

    let unopened = tabbedApp(title: "⠂ Fix the login")
    unopened.refusals = 1
    unopened.retitles = { if $0.looks == 3 { $0.title = "✳ Done" } }
    try expect(try unopened.search(untitledNames), equals: .confirmed, "before the tab is opened too")
    try expect(unopened.title, equals: "✳ Done", "and is kept as well")
}

func testAnElementThatSaysMoreThanTheMarkIsNotTheSession() throws {
    let app = FakeWindows(title: "Fix the login", [
        "window": .init(kind: .window, texts: says("App"), children: ["close", "cross", "label"]),
        "close": .init(kind: .button, texts: { ["Close " + $0.title] }),
        "cross": .init(kind: .button, texts: { ["Close", $0.title] }),
        "label": .init(kind: .label, texts: { ["Closing " + $0.title] }),
    ])
    try expectNotShown(app, sessionNames, "closing the session is the last thing a click may do")
    try expect(app.opened, equals: [], "neither is opened")

    app.nodes["row"] = .init(kind: .button, texts: { [$0.title] })
    app.nodes["window"]?.children = ["close", "cross", "label", "row"]
    try expect(try app.search(untitledNames), equals: .opened, "a drawn tab")
    try expect(app.opened, equals: ["row"], "a button that says the mark and nothing else is one")
}

func testAnElementOffTheScreenIsTriedAgain() throws {
    let app = tabbedApp()
    app.refusals = 3
    try expect(try app.search(sessionNames), equals: .confirmed, "macOS may still be changing spaces")
    try expect(app.opened, equals: ["tab"], "and it is opened once")
}

func testTheUserIsNeverTakenFromWhatTheyWentOnWith() throws {
    let titled = [
        "window": FakeWindows.Node(kind: .window, texts: says("App"), children: ["row"]),
        "row": FakeWindows.Node(kind: .label, texts: says("Fix the login")),
    ]
    // Reading the window and the row, or the five of the app with tabs, is a
    // look. The one after it is the last thing read before opening.
    for reads in [1, 2, 3] {
        let app = FakeWindows(titled)
        app.interruptsAfterReads = reads
        try expect(try app.search(sessionNames), equals: .interrupted, "a key was pressed after \(reads) reads")
        try expect(app.opened, equals: [], "nothing changes under their hands")
    }
    for reads in [1, 5, 6, 10, 11] {
        let app = tabbedApp()
        app.interruptsAfterReads = reads
        try expect(try app.search(untitledNames), equals: .interrupted, "a key was pressed after \(reads) reads")
        try expect(app.opened, equals: [], "not by its mark either")
        try expect(app.title, equals: "✳ Fix the login", "and the title is put back")
        try expect(app.written.isEmpty, equals: reads <= 5, "or was never touched")
    }
}

func testWhatChangedSinceItWasReadIsNotOpened() throws {
    let app = FakeWindows([
        "window": .init(kind: .window, texts: says("App"), children: ["row"]),
        "row": .init(kind: .label, texts: { $0.read.count > 2 ? ["Quit"] : ["Fix the login"] }),
    ])
    try expectNotShown(app, sessionNames, terminal: false, "the app shows something else there now")
    try expect(app.opened, equals: [], "a list may have moved")
}

func testATerminalWhoseTitleNeverShowsGetsItBack() throws {
    let app = FakeWindows(title: "something else", [
        "window": .init(kind: .window, texts: says("App"), children: ["loop"]),
        "loop": .init(kind: .container, texts: says(), children: ["window", "loop"]),
    ])
    try expectNotShown(app, sessionNames, "an app that writes titles of its own")
    try expect(app.written.first?.hasPrefix("\u{1B}[22;0t"), equals: true, "the terminal saves its title first")
    try expect(app.written.filter { $0.contains("\u{1B}[22;0t") }.count, equals: 1, "once")
    try expect(app.written.last, equals: "\u{1B}]0;Fix the login\u{07}\u{1B}[23;0t", "and recovers it over the best guess")
}

func testNothingIsLookedAtWithoutThePermission() throws {
    let app = tabbedApp()
    app.areReadable = false
    do {
        _ = try app.search(sessionNames)
        throw TestFailure.expectation("a search that could see nothing ended well")
    } catch let error as FocusError {
        try expect(error, equals: .accessibilityNotAllowed, "the reason is one the user can act on")
    }
    try expect(app.looks, equals: 0, "no window is asked for")
    try expect(app.written, equals: [], "and the terminal is left alone")
}

private func expectNotShown(
    _ app: FakeWindows, _ names: PaneNames, terminal: Bool = true, _ reason: String
) throws {
    do {
        let arrival = try app.search(names, terminal: terminal, patience: 0.08)
        throw TestFailure.expectation("\(reason): \(arrival)")
    } catch let error as FocusError {
        try expect(error, equals: .sessionNotShown, reason)
    }
}

// MARK: - The mark and the terminal

func testAMarkCarriesNothingATerminalWouldObey() throws {
    let hostile = SessionMark(label: "x\u{07}\u{1B}]52;c;cm0=\u{07}")
    try expect(hostile.sequence.filter { $0 == "\u{1B}" || $0 == "\u{07}" }.count, equals: 2, "one title, with no escape inside")
    try expect(SessionMark(label: "\u{9D}0;x").text.unicodeScalars.contains("\u{9D}"), equals: false, "nor an 8-bit one")

    let long = SessionMark(label: String(repeating: "é", count: 400))
    try expect(long.text.utf8.count < 256, equals: true, "Ghostty ignores a longer title")
    try expect(SessionMark(label: "x").text == SessionMark(label: "x").text, equals: false, "no two searches share a mark")

    var written: [String] = []
    long.remove(restoring: nil) { text, _ in
        written.append(text)
        return written.count == 3
    }
    try expect(written.count, equals: 3, "a busy terminal is asked again, and only until it takes it")
}

func testATitleIsReadWhereTheMarkIs() throws {
    let mark = SessionMark(label: "x")
    try expect(
        mark.replaced(in: ["Tab 1", "tester — \(mark.text) — zsh"], before: ["Tab 1", "tester — ✳ Real — zsh"]), equals: "✳ Real",
        "the same text of the same element, less what the app adds"
    )
    try expect(mark.replaced(in: ["Tab 1", mark.text], before: ["Tab 1"]), equals: nil, "it said no title before")
    let family = "👩\u{200D}💻 Fix \u{200F}the login"
    try expect(mark.replaced(in: [mark.text], before: [family]), equals: family, "what was in the terminal goes back as it was")
    try expect(mark.replaced(in: [mark.text], before: ["a\u{1B}]52;c;x"]), equals: nil, "but nothing it would obey")

    // The tab had no title, and its window said another tab's.
    let app = tabbedApp(title: "")
    try expect(try app.search(untitledNames), equals: .confirmed, "the tab is found all the same")
    try expect(app.title, equals: "Fix the login", "the best guess, not the title of the tab that was in front")
}

func testOnlyATerminalOfThisUserIsWrittenTo() throws {
    let primary = posix_openpt(O_RDWR | O_NOCTTY)
    guard primary >= 0, grantpt(primary) == 0, unlockpt(primary) == 0, let name = ptsname(primary) else {
        throw TestFailure.expectation("could not open a pseudo-terminal")
    }
    defer { close(primary) }
    let writer = try TerminalWriter(tty: String(cString: name)).unwrap(or: "a terminal of this user is refused")
    try expect(writer.write("\u{1B}]0;x\u{07}"), equals: true, "it takes the title")
    var buffer = [UInt8](repeating: 0, count: 32)
    let count = read(primary, &buffer, buffer.count)
    try expect(String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self), equals: "\u{1B}]0;x\u{07}", "as it was written")

    for path in ["/dev/null", "/dev/ttys004/../null", "/tmp/ttys004", "ttys004", "/dev/tty.usb", ""] {
        try expect(TerminalWriter(tty: path) == nil, equals: true, "not a terminal: \(path)")
    }
}

func testAFullTerminalIsNotWaitedFor() throws {
    let primary = posix_openpt(O_RDWR | O_NOCTTY)
    guard primary >= 0, grantpt(primary) == 0, unlockpt(primary) == 0, let name = ptsname(primary),
          let writer = TerminalWriter(tty: String(cString: name)) else {
        throw TestFailure.expectation("could not open a pseudo-terminal")
    }
    let text = String(repeating: "x", count: 250)
    let taken = (0..<1_000).prefix { _ in writer.write(text) }.count
    _ = fcntl(primary, F_SETFL, O_NONBLOCK)
    var buffer = [UInt8](repeating: 0, count: 65_536)
    var received = 0
    while case let count = read(primary, &buffer, buffer.count), count > 0 { received += count }
    // Closed first: a terminal waits for its last output to be read.
    close(primary)
    withExtendedLifetime(writer) {}
    try expect((1..<1_000).contains(taken), equals: true, "nobody reads it, and the click goes on")
    try expect(received, equals: taken * 250, "a title is written whole")
}

func testATerminalThatStopsReadingDoesNotKeepTheMark() throws {
    try withProcessOnATerminal { _, primary in
        let writer = try ptsname(primary).flatMap { TerminalWriter(tty: String(cString: $0)) }.unwrap(or: "a terminal of this user")
        let app = tabbedApp()
        app.retitles = { _ in }
        let search = PaneSearch(app, patience: 0.3, pause: 0.001)
        // As long as a mark gets, so four of them would leave no room.
        let names = PaneNames(owner: nil, title: nil, label: String(repeating: "x", count: 150))
        _ = try? search.open(names) { writer.write($0, leaving: $1) }
        _ = fcntl(primary, F_SETFL, O_NONBLOCK)
        var buffer = [UInt8](repeating: 0, count: 4_096)
        let count = read(primary, &buffer, buffer.count)
        let received = String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self)
        try expect(received.contains("\u{2060}"), equals: true, "it was marked, and nobody read it")
        try expect(received.hasSuffix("\u{1B}[23;0t"), equals: true, "and what comes last takes the mark away")
    }
}

/// A process on a terminal of its own, whose other end is `primary`.
private func withProcessOnATerminal(_ body: (_ child: pid_t, _ primary: Int32) throws -> Void) throws {
    var primary: Int32 = -1
    let child = forkpty(&primary, nil, nil, nil)
    if child == 0 {
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("30"), nil]
        execv("/bin/sleep", &arguments)
        _exit(1)
    }
    guard child > 0 else { throw TestFailure.expectation("could not start a process on a terminal") }
    defer {
        kill(child, SIGKILL)
        waitpid(child, nil, 0)
        close(primary)
    }
    // The child takes its terminal after the fork returns here.
    for _ in 0..<400 where SystemProcessScanner.controllingTTY(of: child) == nil { usleep(5_000) }
    try body(child, primary)
}

func testATerminalIsOnlyTheOneItsProcessHasNow() throws {
    try withProcessOnATerminal { child, primary in
        let tty = String(cString: try ptsname(primary).unwrap(or: "the terminal has a name"))
        let identity = try SystemProcessScanner.processIdentity(of: child).unwrap(or: "the process has an identity")

        try expect(TerminalOwner(processID: child, identity: identity, tty: nil).terminal, equals: tty, "the kernel says which")
        try expect(TerminalOwner(processID: child, identity: nil, tty: tty).terminal, equals: tty, "and agrees with tmux")
        try expect(TerminalOwner(processID: child, identity: nil, tty: "/dev/ttys999").terminal, equals: nil, "or does not")
        let earlier = ProcessIdentity(processID: child, kernelStartTimeMicroseconds: identity.kernelStartTimeMicroseconds - 1)
        try expect(TerminalOwner(processID: child, identity: earlier, tty: nil).terminal, equals: nil, "another process has the PID")
    }
}

// MARK: - From a click

/// What a click asked to look for, and how it ended.
private func searchingClick(
    _ session: AgentSession,
    host: HostApplication? = editorHost,
    client: HostApplication? = nil,
    onSharedService: Bool = false,
    failing: FocusError? = nil,
    finding: Result<Bool, FocusError> = .success(true)
) throws -> (ending: String, names: [PaneNames]) {
    var hosts: [pid_t: HostApplication] = [:]
    hosts[42] = host
    hosts[502] = client
    let locator = HostLocator(
        applications: FakeHostApplications(Array(hosts.values)),
        ancestors: { hosts[$0].map { [$0.processID] } ?? [] },
        executablePath: { _ in nil },
        bundleIdentifier: { _ in nil }
    )
    var names: [PaneNames] = []
    let outcome = try FocusService.focus(
        session,
        locator: locator,
        patience: 0.01,
        isSharedService: { _ in onSharedService },
        run: { if let failing, !$0.isEmpty { throw failing } },
        tmux: { query in
            let answer = query.contains("list-panes") ? "42 /dev/ttys007 %7" : "300 502 /dev/ttys002"
            return BoundedProcessResult(status: 0, output: Data(answer.utf8))
        },
        search: { _, wanted in
            names.append(wanted)
            return try finding.get()
        }
    )
    switch outcome {
    case .selected: return ("selected", names)
    case let .raised(host, nil): return ("raised \(host.name)", names)
    case let .raised(host, failure?): return ("raised \(host.name) after \(failure)", names)
    }
}

private let sessionProcess = ProcessIdentity(processID: 42, kernelStartTimeMicroseconds: 1_000)
private let sessionTerminal = TerminalOwner(processID: 42, identity: sessionProcess, tty: nil)

private func titledSession(
    _ title: String?, _ terminal: TerminalContext = TerminalContext(), process: ProcessIdentity = sessionProcess
) -> AgentSession {
    AgentSession(
        tool: .opencode, sessionID: "hosted", pid: process.processID, processIdentity: process, status: .working, cwd: "/tmp/hosted-project",
        startedAt: Date(timeIntervalSince1970: 1_000), updatedAt: Date(timeIntervalSince1970: 1_000),
        terminal: terminal, sessionTitle: title
    )
}

func testAClickSearchesOnlyWhenAskedTo() throws {
    let app = FakeWindows([
        "window": .init(kind: .window, texts: says("App"), children: ["row"]),
        "row": .init(kind: .label, texts: says("Fix the login")),
    ])
    let applications = FakeHostApplications([editorHost])
    let recorded = TerminalContext(hostBundleIdentifier: editorHost.bundleIdentifier)
    let session = titledSession("Fix the login", recorded)
    guard case .raised(_, nil) = try FocusService.focus(session, in: applications) else {
        throw TestFailure.expectation("with the setting off the app is only raised")
    }
    try expect(app.looks, equals: 0, "and nothing in it is read")
    _ = try FocusService.focus(titledSession(nil, recorded), in: applications, searching: { _ in app })
    try expect(app.looks, equals: 0, "nor when its process has no terminal and it has no title")
    guard case .raised(_, nil) = try FocusService.focus(session, in: applications, searching: { _ in app }) else {
        throw TestFailure.expectation("an opened row is not proof that the session is in front")
    }
    try expect(app.opened, equals: ["row"], "it is opened all the same")
}

func testAClickMarksTheTerminalOfTheSessionsProcess() throws {
    try withProcessOnATerminal { child, primary in
        let app = tabbedApp()
        _ = fcntl(primary, F_SETFL, O_NONBLOCK)
        // The app draws what its end of the terminal receives.
        let draw = { (app: FakeWindows) in
            var buffer = [UInt8](repeating: 0, count: 4_096)
            let count = read(primary, &buffer, buffer.count)
            if count > 0 { _ = app.write(String(decoding: buffer.prefix(count), as: UTF8.self)) }
        }
        app.retitles = draw
        let process = try SystemProcessScanner.processIdentity(of: child).unwrap(or: "the process has an identity")
        let recorded = TerminalContext(hostBundleIdentifier: editorHost.bundleIdentifier, tty: "/dev/ttys999")
        let outcome = try FocusService.focus(
            titledSession(nil, recorded, process: process), in: FakeHostApplications([editorHost]), searching: { _ in app }
        )
        guard case .selected = outcome else { throw TestFailure.expectation("not selected: \(outcome)") }
        draw(app)
        try expect(app.title, equals: "✳ Fix the login", "its own title is back")
    }
}

func testAnAppThatOffersNoWayIsSearched() throws {
    let terminal = TerminalContext(tty: "/dev/ttys004", windowTitleHint: "hosted-project — claude")
    let found = try searchingClick(titledSession(nil, terminal))
    try expect(found.ending, equals: "selected", "a session found by its mark is in front")
    try expect(
        found.names, equals: [PaneNames(owner: sessionTerminal, title: nil, label: "hosted-project — claude")],
        "the terminal is its process's, whatever is on record, and a hint that may be a guess is only a label"
    )
    try expect(try searchingClick(titledSession(nil, terminal), finding: .success(false)).ending, equals: "raised \(editorHost.name)", "no claim")
    try expect(
        try searchingClick(titledSession(nil, terminal), finding: .failure(.sessionNotShown)).ending,
        equals: "raised \(editorHost.name) after \(FocusError.sessionNotShown)", "the menu says so"
    )
    try expect(try searchingClick(hostedSession(terminal)).names, equals: [], "a PID alone may be another process's by now")

    let held = TerminalContext(
        herdrCoreTerminalID: "t7", herdrCoreSocketPath: "/tmp/core.sock", windowTitleHint: "Fix the login"
    )
    let names = try searchingClick(titledSession("Its own", held)).names.first.unwrap(or: "searched")
    try expect(names.title, equals: "Fix the login", "the title herdr-core gives its pane is the one its host shows")
    let current = names.current { $0.terminalID == "t7" ? "Read the file" : nil }
    try expect([current.title, current.label], equals: ["Read the file", "Read the file"], "asked again at the click")
    try expect(names.current { _ in nil }, equals: names, "or the last one known")
    try expect(try searchingClick(titledSession("Its own")).names.first?.title, equals: "Its own", "and an agent its session")
}

func testASharedServiceLendsOnlyTheSessionsOwnTitle() throws {
    let inherited = TerminalContext(
        herdrCoreTerminalID: "t7", herdrCoreSocketPath: "/tmp/core.sock", windowTitleHint: "Another window"
    )
    let untitled = try searchingClick(titledSession(nil, inherited), onSharedService: true)
    try expect(untitled.names, equals: [], "the terminal and the pane are those of whichever window started it")
    try expect(untitled.ending, equals: "raised \(editorHost.name)", "so the app is all there is")
    let titled = try searchingClick(titledSession("Its own title", inherited), onSharedService: true)
    try expect(titled.names, equals: [PaneNames(owner: nil, title: "Its own title", label: "Its own title")], "a title is its own")
}

func testMultiplexersAreSearchedByWhatTheirHostShows() throws {
    let tmux = TerminalContext(
        termProgram: "tmux", tmuxPane: "%7", tmuxSocketPath: "/tmp/tmux-work/default", tty: "/dev/ttys007"
    )
    let inTmux = try searchingClick(hostedSession(tmux), host: nil, client: editorHost)
    try expect(
        inTmux.names.map(\.owner), equals: [TerminalOwner(processID: 502, identity: nil, tty: "/dev/ttys002")],
        "the host shows the title of tmux's client"
    )
    try expect(inTmux.names.map(\.title), equals: [nil], "not the session's")
    try expect(
        try searchingClick(hostedSession(tmux), host: nil, client: editorHost, finding: .failure(.sessionNotShown)).ending,
        equals: "raised \(editorHost.name)", "its pane is selected all the same"
    )
    try expect(
        try searchingClick(hostedSession(tmux), host: nil, client: editorHost, finding: .failure(.accessibilityNotAllowed)).ending,
        equals: "raised \(editorHost.name) after \(FocusError.accessibilityNotAllowed)", "only the user can give the permission back"
    )
    let refused = try searchingClick(
        hostedSession(tmux), host: nil, client: ghosttyHost, failing: .commandFailed("/usr/bin/osascript", 1)
    )
    try expect(refused.ending, equals: "selected", "the pane is selected, and the search stands in for the script")
    let unselected = try searchingClick(
        hostedSession(tmux), host: nil, client: ghosttyHost, failing: .commandFailed("/opt/homebrew/bin/tmux", 1)
    )
    try expect(unselected.names, equals: [], "its tab would show another pane")
    let herdr = TerminalContext(herdrPaneID: "pane-17", herdrSocketPath: "/tmp/herdr.sock")
    try expect(try searchingClick(titledSession("Its own title", herdr)).names, equals: [], "Herdr shows its own title, not its pane's")
}

func testTheAppsOwnWayComesFirst() throws {
    let surface = TerminalContext(ghosttyTerminalID: "surface-1")
    let exact = try searchingClick(titledSession(nil, surface), host: ghosttyHost)
    try expect(exact.names, equals: [], "a session already selected is not looked for")

    let refused = FocusError.commandFailed("/usr/bin/osascript", 1)
    let second = try searchingClick(titledSession(nil, surface), host: ghosttyHost, failing: refused)
    try expect(second.ending, equals: "selected", "the search stands in for a script that failed")
    let neither = try searchingClick(
        titledSession(nil, surface), host: ghosttyHost, failing: refused, finding: .failure(.sessionNotShown)
    )
    try expect(neither.ending, equals: "raised Ghostty after \(refused)", "the first reason is the one to act on")
}

func testAMissingPermissionIsNamed() throws {
    try expect(
        SessionActionMessage.focusResult(.raised(editorHost, failure: FocusError.accessibilityNotAllowed)),
        equals: "Opened \(editorHost.name). To find this session in it, allow Moonglade in"
            + " System Settings › Privacy & Security › Accessibility.",
        "the user turned the search on, so they can finish"
    )
    try expect(
        SessionActionMessage.focusResult(.raised(editorHost, failure: FocusError.sessionNotShown)),
        equals: "Opened \(editorHost.name), but could not find this session in it.", "an app it does not work in"
    )
}
