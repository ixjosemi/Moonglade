import AppKit
import SwiftUI

import MoongladeCore

/// An accessory app with only a Settings scene has no File menu, so nothing
/// gives the window the shortcut its close button implies.
private final class SetupWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
              event.charactersIgnoringModifiers == "w" else { return false }
        performClose(nil)
        return true
    }
}

/// Owns the setup window. It is an AppKit window rather than a SwiftUI scene
/// because macOS 14 presents a `Window` scene at every launch, and this one
/// may open by itself only at the first.
@MainActor
final class SetupWindowController: NSObject, NSWindowDelegate {
    private static let refreshInterval: Duration = .seconds(2)

    private let setup: SetupController
    private var window: NSWindow?
    private var refreshTask: Task<Void, Never>?

    init(setup: SetupController) {
        self.setup = setup
    }

    func show() {
        let window = window ?? makeWindow()
        self.window = window
        startRefreshing()
        // As the Settings window opens. macOS 14 treats this as a request: it
        // leaves the keyboard where it is when the user has moved on to
        // another app since launching this one.
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = SetupWindow(contentViewController: NSHostingController(rootView: SetupView(
            setup: setup,
            // The jump put the terminal in front. Show the result again
            // without taking the keyboard back: there is no Dock icon to
            // return to this window with.
            onJumpTested: { [weak self] in self?.window?.orderFrontRegardless() },
            onDone: { [weak self] in self?.window?.close() }
        )))
        window.title = "Moonglade Setup"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    /// Access can change in System Settings, a terminal can open, and at the
    /// first launch the installer is still wiring the hooks, all without the
    /// window hearing of it. It looks again for as long as it is open.
    private func startRefreshing() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [setup] in
            while !Task.isCancelled {
                await setup.refresh()
                try? await Task.sleep(for: Self.refreshInterval)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        refreshTask?.cancel()
        refreshTask = nil
        window = nil
    }
}

extension SetupSystem {
    /// This Mac, with the three questions only AppKit answers.
    static let thisMac = SetupSystem.live(
        isInstalled: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleIdentifier) != nil },
        isRunning: { !NSRunningApplication.runningApplications(withBundleIdentifier: $0.bundleIdentifier).isEmpty },
        isInFront: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == $0.bundleIdentifier }
    )
}