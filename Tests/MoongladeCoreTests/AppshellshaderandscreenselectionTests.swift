import Foundation

import MoongladeCore

// AppKit's screen coordinates are unflipped: the top pixel row of a display
// reports `y == frame.maxY`, and the shared edge of two stacked displays
// belongs to the lower one, as `NSMouseInRect` decides.
func testDisplayFrameCountsTheTopPixelRowAsOnTheDisplay() throws {
    let frame = DisplayFrame(minX: 0, minY: 0, width: 1_512, height: 982)

    try expect(frame.contains(DisplayPoint(x: 700, y: 982)), equals: true, "top pixel row")
    try expect(frame.contains(DisplayPoint(x: 700, y: 0)), equals: false, "below the bottom edge")
    try expect(frame.contains(DisplayPoint(x: 0, y: 500)), equals: true, "leading edge")
    try expect(frame.contains(DisplayPoint(x: 1_512, y: 500)), equals: false, "past the trailing edge")
    try expect(frame.contains(DisplayPoint(x: 700, y: 982.5)), equals: false, "above the top edge")
}

func testPointerOnTheTopRowKeepsItsOwnDisplayInPointerMode() throws {
    let displays = [
        DisplaySnapshot(id: 1, frame: DisplayFrame(minX: 0, minY: 0, width: 1_512, height: 982)),
        DisplaySnapshot(id: 2, frame: DisplayFrame(minX: 1_512, minY: 0, width: 2_560, height: 1_440)),
    ]

    try expect(
        ScreenSelection.selectDisplayIDs(
            mode: .pointer,
            pointerLocation: DisplayPoint(x: 2_000, y: 1_440),
            focusedDisplayID: 1,
            lastSelectedDisplayID: 2,
            displays: displays
        ),
        equals: [2],
        "a pointer slammed to the top edge stays on its display"
    )
}

func testVerticallyStackedDisplaysGiveTheSharedEdgeToTheLowerDisplay() throws {
    let lower = DisplaySnapshot(id: 1, frame: DisplayFrame(minX: 0, minY: 0, width: 1_512, height: 982))
    let upper = DisplaySnapshot(id: 2, frame: DisplayFrame(minX: 0, minY: 982, width: 2_560, height: 1_440))
    let displays = [upper, lower]

    let selectedAt: (CGFloat) -> UInt32? = { y in
        ScreenSelection.selectDisplayID(
            mode: .pointer,
            pointerLocation: DisplayPoint(x: 700, y: y),
            focusedDisplayID: nil,
            lastSelectedDisplayID: nil,
            displays: displays
        )
    }
    try expect(selectedAt(982), equals: 1, "the shared edge is the lower display's top row")
    try expect(selectedAt(982.5), equals: 2, "just above the shared edge is the upper display")
    try expect(selectedAt(2_422), equals: 2, "the upper display's top row")
    try expect(
        lower.frame.contains(DisplayPoint(x: 700, y: 982))
            && !upper.frame.contains(DisplayPoint(x: 700, y: 982)),
        equals: true,
        "exactly one display owns the shared edge"
    )
}

func testSelectionTrackingIsUnnecessaryWithOneDisplay() throws {
    try expect(PanelSynchronizationPolicy.needsSelectionTracking(displayCount: 0), equals: false, "no display")
    try expect(PanelSynchronizationPolicy.needsSelectionTracking(displayCount: 1), equals: false, "one display")
    try expect(PanelSynchronizationPolicy.needsSelectionTracking(displayCount: 2), equals: true, "two displays")
}

func testTheFocusedWindowIsQueriedOnlyWhenItCanChooseADisplay() throws {
    let query: (ScreenSelectionMode, Bool, Int) -> Bool = { mode, pointerIsOnDisplay, displayCount in
        PanelSynchronizationPolicy.needsFocusedWindowQuery(
            mode: mode,
            pointerIsOnDisplay: pointerIsOnDisplay,
            displayCount: displayCount
        )
    }
    try expect(query(.focusedWindow, true, 2), equals: true, "focused mode with two displays")
    try expect(query(.focusedWindow, true, 1), equals: false, "focused mode with one display")
    try expect(query(.pointer, false, 2), equals: true, "pointer off every display falls back to focus")
    try expect(query(.pointer, false, 1), equals: false, "one display needs no fallback")
    try expect(query(.pointer, true, 2), equals: false, "pointer on a display decides alone")
    try expect(query(.allDisplays, false, 2), equals: false, "all displays never asks")
}

/// The library the app ships, read from the source tree the tests were
/// compiled from, so a library this OS's Metal rejects fails here.
private let committedRippleLibraryURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("Sources/MoongladeApp/Resources/default.metallib")

func testTheCommittedRippleLibraryLoadsOnThisSystem() throws {
    do {
        try ShaderLibraryProbe.validate(libraryAt: committedRippleLibraryURL, containing: "expansionRipple")
    } catch {
        throw TestFailure.expectation("committed default.metallib does not load here: \(error)")
    }
}

func testAShaderLibraryMetalCannotLoadIsRejected() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("moonglade-shader-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let unloadable = directory.appendingPathComponent("default.metallib")
    try Data("not a metal library".utf8).write(to: unloadable)

    var rejected = false
    do {
        try ShaderLibraryProbe.validate(libraryAt: unloadable, containing: "expansionRipple")
    } catch {
        rejected = true
    }
    try expect(rejected, equals: true, "an unloadable library is rejected")
}

func testAShaderLibraryWithoutTheFunctionIsRejected() throws {
    do {
        try ShaderLibraryProbe.validate(libraryAt: committedRippleLibraryURL, containing: "noSuchShader")
        throw TestFailure.expectation("a library without the function was accepted")
    } catch let error as ShaderLibraryError {
        try expect(error, equals: .missingFunction("noSuchShader"), "missing function error")
    }
}

/// The shipped failure: a library built for a newer Metal language than the
/// running OS supports. The VERS tag holds the AIR and language versions as
/// little-endian 16-bit pairs; raising the language major past any OS is
/// what macOS 14 and 15 see in a library compiled for macOS 26.
func testAShaderLibraryForANewerMetalLanguageIsRejected() throws {
    var library = try Data(contentsOf: committedRippleLibraryURL)
    let tag = Data("VERS".utf8)
    guard let range = library.range(of: tag) else {
        throw TestFailure.expectation("committed library has no VERS tag")
    }
    library[range.lowerBound + 10] = 99
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("moonglade-shader-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let tooNew = directory.appendingPathComponent("default.metallib")
    try library.write(to: tooNew)

    var rejected = false
    do {
        try ShaderLibraryProbe.validate(libraryAt: tooNew, containing: "expansionRipple")
    } catch {
        rejected = true
    }
    try expect(rejected, equals: true, "a library for a newer Metal language is rejected")
}


/// The pill hangs `pillTopGap` below the screen edge. Its compact target
/// spans that gap and starts one point above the panel, because the top
/// pixel row lands exactly on the rounded path's top boundary, which a
/// path's containment test leaves out.
func testThePillTargetReachesTheTopEdgeOfTheScreen() throws {
    let panelTopY: CGFloat = 1_000
    let pillHeight: CGFloat = 16
    let isInsidePill: (DisplayFrame, CGFloat) -> Bool = { frame, pointerY in
        HoverInteraction.shouldScheduleExpansion(
            pointer: DisplayPoint(x: 400, y: pointerY),
            compactFrame: frame,
            panelOriginX: 0,
            panelTopY: panelTopY,
            isExpanded: false,
            cornerStyle: .bubble,
            topShoulderRadius: HangingNotchMetrics.topShoulderRadius,
            bottomCornerRadius: HangingNotchMetrics.bottomCornerRadius
        )
    }
    let pillOnly = DisplayFrame(minX: 340, minY: NotchLayout.pillTopGap, width: 120, height: pillHeight)
    let flushWithTheEdge = DisplayFrame(
        minX: 340, minY: 0, width: 120, height: NotchLayout.pillTopGap + pillHeight
    )
    let withOverhang = DisplayFrame(
        minX: 340, minY: -1, width: 120, height: 1 + NotchLayout.pillTopGap + pillHeight
    )

    try expect(isInsidePill(pillOnly, panelTopY), equals: false, "the pill alone misses the top row")
    try expect(isInsidePill(pillOnly, panelTopY - 2), equals: false, "the pill alone misses the gap")
    try expect(isInsidePill(flushWithTheEdge, panelTopY), equals: false, "the top row sits on the path's boundary")
    try expect(isInsidePill(withOverhang, panelTopY), equals: true, "the top row hovers the pill")
    try expect(isInsidePill(withOverhang, panelTopY - 2), equals: true, "the gap hovers the pill")
    try expect(isInsidePill(withOverhang, panelTopY - 10), equals: true, "the pill itself")
    try expect(isInsidePill(withOverhang, panelTopY - 25), equals: false, "below the pill")

    let region = HangingNotchInteractionRegion(
        frame: withOverhang,
        cornerStyle: .bubble,
        topShoulderRadius: HangingNotchMetrics.topShoulderRadius,
        bottomCornerRadius: HangingNotchMetrics.bottomCornerRadius
    )
    try expect(region.contains(DisplayPoint(x: 400, y: 0)), equals: true, "the top row clicks the pill")
}
