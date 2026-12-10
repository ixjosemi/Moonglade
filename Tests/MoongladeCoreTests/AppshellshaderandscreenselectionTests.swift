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
