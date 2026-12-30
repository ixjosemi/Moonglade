import AppKit
import SwiftUI

import MoongladeCore

/// An accessory app with only a Settings scene has no File menu, so nothing
/// gives the window the shortcut its close button implies. Esc does nothing:
/// AppKit closes panels with it, not windows, and here it would cancel nothing.
private final class SetupWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
              event.charactersIgnoringModifiers == "w" else { return false }
        performClose(nil)
        return true
    }

    /// AppKit keeps a titled window below the menu bar, which is where this
    /// one leaves to.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Owns the setup window. It is an AppKit window, like the notch panel,
/// because the app delegate decides when it opens: SwiftUI opens a `Window`
/// scene through `openWindow`, an action only views have.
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
        // Then the window must not wait behind that app: it opens by itself
        // only once, and there is no Dock icon to find it with. This shows it
        // in front and leaves the keyboard alone.
        window.orderFrontRegardless()
    }

    private func makeWindow() -> NSWindow {
        setup.begin()
        let window = SetupWindow(
            contentRect: NSRect(origin: .zero, size: SetupView.size),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let content = NSHostingView(rootView: SetupView(setup: setup) { [weak self] duration in
            self?.leave(over: duration)
        })
        // The sky runs under the title bar, which would otherwise be added to
        // the window's height.
        content.safeAreaRegions = []
        window.contentView = content
        window.title = "Moonglade Setup"
        // The photograph is the whole window, so it is also what drags it.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    /// Agents get installed, or connected from a terminal, without the window
    /// hearing of it. It looks again for as long as it is open.
    private func startRefreshing() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [setup] in
            while !Task.isCancelled {
                await setup.refresh()
                try? await Task.sleep(for: Self.refreshInterval)
            }
        }
    }

    /// Carries the window up to the notch while the view shrinks its content.
    /// Only the content may show meanwhile: the window itself keeps its size.
    private func leave(over duration: TimeInterval) {
        guard let window, let screen = window.screen, duration > 0 else {
            window?.close()
            return
        }
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.standardWindowButton(.closeButton)?.isHidden = true
        let target = NSRect(
            x: screen.frame.midX - window.frame.width / 2,
            y: screen.frame.maxY - window.frame.height,
            width: window.frame.width,
            height: window.frame.height
        )
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.6, 0, 0.3, 1)
            window.animator().setFrame(target, display: true)
        } completionHandler: {
            MainActor.assumeIsolated { window.close() }
        }
    }

    func windowWillClose(_ notification: Notification) {
        refreshTask?.cancel()
        refreshTask = nil
        window = nil
        setup.end()
    }
}
