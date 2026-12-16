import Foundation
import Metal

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

/// The loader the app hands the probe. Metal stays out of MoongladeCore,
/// which the hook CLI links, so the tests load through Metal themselves.
private func metalFunctionNames(at url: URL) throws -> [String] {
    guard let device = MTLCreateSystemDefaultDevice() else {
        throw ShaderLibraryError.noMetalDevice
    }
    return try device.makeLibrary(URL: url).functionNames
}

private func validateRippleLibrary(at url: URL, containing functionName: String = "expansionRipple") throws {
    try ShaderLibraryProbe.validate(containing: functionName) {
        try metalFunctionNames(at: url)
    }
}

func testTheCommittedRippleLibraryLoadsOnThisSystem() throws {
    do {
        try validateRippleLibrary(at: committedRippleLibraryURL)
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
        try validateRippleLibrary(at: unloadable)
    } catch {
        rejected = true
    }
    try expect(rejected, equals: true, "an unloadable library is rejected")
}

func testAShaderLibraryWithoutTheFunctionIsRejected() throws {
    do {
        try validateRippleLibrary(at: committedRippleLibraryURL, containing: "noSuchShader")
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
        try validateRippleLibrary(at: tooNew)
    } catch {
        rejected = true
    }
    try expect(rejected, equals: true, "a library for a newer Metal language is rejected")
}

func testAShaderLibraryLoaderFailureReachesTheCaller() throws {
    do {
        try ShaderLibraryProbe.validate(containing: "expansionRipple") {
            throw ShaderLibraryError.noMetalDevice
        }
        throw TestFailure.expectation("a failing loader was accepted")
    } catch let error as ShaderLibraryError {
        try expect(error, equals: .noMetalDevice, "the loader's error")
    }
}

func testAShaderLibraryIsAcceptedOnlyWithTheFunction() throws {
    var loads = 0
    try ShaderLibraryProbe.validate(containing: "expansionRipple") {
        loads += 1
        return ["otherShader", "expansionRipple"]
    }
    try expect(loads, equals: 1, "the library is loaded once")
    do {
        try ShaderLibraryProbe.validate(containing: "expansionRipple") { ["otherShader"] }
        throw TestFailure.expectation("a library without the function was accepted")
    } catch let error as ShaderLibraryError {
        try expect(error, equals: .missingFunction("expansionRipple"), "missing function error")
    }
}
