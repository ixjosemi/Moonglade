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
